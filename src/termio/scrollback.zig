//! Recent output of a terminal for showing again after a relaunch (see
//! ScrollbackRestore.swift in the macOS app).
//!
//! Without a running job, that is the last rows of the primary screen.
//! A job still running at quit is hung up so it prints its exit output,
//! but full-screen programs (Claude Code, vim) draw on a screen that is
//! gone once they exit, and inline ones may erase their UI. So before the
//! hangup, `JobScreen.take` keeps the shell history up to the job's
//! command line and the screen the job showed; `dump` then adds only what
//! the job printed after that, such as a "claude --resume <id>" hint:
//!
//! ```
//! % claude                      history, up to the command line
//! ╭────────────────────────╮    the job's last screen
//! │ ...                    │
//! Resume this session with:     exit output
//! claude --resume <uuid>
//! ```
const std = @import("std");
const Allocator = std.mem.Allocator;
const terminal = @import("../terminal/main.zig");
const Terminal = terminal.Terminal;
const Screen = terminal.Screen;
const Pin = terminal.Pin;

/// Goes between pieces of output so styles and links don't carry over.
const separator = "\x1b[0m\x1b]8;;\x1b\\\r\n";

/// Remembers where the command the shell is running started, from the
/// shell's OSC 133 marks: C (command start) and D (command end). Programs
/// may send these marks too while they run (omp marks each user message
/// with A B C D), so marks nest and only the outermost C counts.
pub const CommandTracker = struct {
    /// Cursor position at the outermost open C, tracked on the primary
    /// screen. Null when no command runs or it started elsewhere.
    start: ?*Pin = null,

    /// Number of C marks not yet closed by a D.
    depth: u32 = 0,

    /// OSC 133;C. Call before the terminal handles the mark.
    pub fn commandStart(self: *CommandTracker, t: *Terminal) void {
        defer self.depth +|= 1;
        if (self.depth > 0) return;
        self.clear(t);
        if (t.screens.active_key != .primary) return;
        const screen = t.screens.active;
        self.start = screen.pages.trackPin(screen.cursor.page_pin.*) catch null;
    }

    /// OSC 133;D.
    pub fn commandEnd(self: *CommandTracker, t: *Terminal) void {
        self.depth -|= 1;
        if (self.depth == 0) self.clear(t);
    }

    fn clear(self: *CommandTracker, t: *Terminal) void {
        const p = self.start orelse return;
        self.start = null;
        const primary = t.screens.get(.primary) orelse return;
        primary.pages.untrackPin(p);
    }

    /// The first row of the running command's output, or null if unknown.
    /// Shells send C at the start of the line after the command line
    /// (zsh, bash), or at its end.
    pub fn outputStart(self: *const CommandTracker) ?Pin {
        const p = self.start orelse return null;
        if (p.garbage) return null;
        var pin = p.*;
        if (pin.x != 0) pin = pin.down(1) orelse return null;
        pin.x = 0;
        return pin;
    }
};

/// What a foreground job showed just before it was hung up.
pub const JobScreen = struct {
    /// Up to two screens of history ending at the job's command line,
    /// then the screen the job showed, as VT.
    output: []u8,

    /// The top row of the primary screen's active area at `take`, tracked.
    /// Rows from here on that changed or were added since are new output.
    /// A job that clears the screen and prints its exit output at the top
    /// changes these rows in place.
    active_top: *Pin,

    /// Hashes of the primary rows from `active_top` on, at `take`.
    rows: []u64,

    /// Keep the screen the job shows. `command_output` is where the job's
    /// output starts (`CommandTracker.outputStart`), if known.
    pub fn take(
        alloc: Allocator,
        t: *Terminal,
        command_output: ?Pin,
    ) !JobScreen {
        const primary = t.screens.get(.primary).?;
        const pages = &primary.pages;
        const on_alt = t.screens.active_key == .alternate;
        const active_top = pages.getTopLeft(.active);
        const active_bottom = pages.getBottomRight(.active).?;
        var cursor_row = primary.cursor.page_pin.*;
        cursor_row.x = 0;

        // The job's rows on the primary screen begin at `job_top`, below
        // the history. A job on the alternate screen has none yet.
        const fallback = if (on_alt) cursor_row else active_top;
        const job_top: Pin = top: {
            const start = command_output orelse break :top fallback;
            // A command start below what's there is stale.
            const limit = if (on_alt) cursor_row else active_bottom;
            if (limit.before(start)) break :top fallback;
            break :top start;
        };

        var out: Pieces = .{ .alloc = alloc };
        errdefer out.deinit();
        if (job_top.up(1)) |end| try out.rows(primary, end, @as(usize, pages.rows) * 2);
        if (on_alt) {
            // Leading blank rows, such as above a program that drew
            // below the cursor, aren't worth keeping.
            const screen = t.screens.active;
            const bottom = screen.pages.getBottomRight(.active).?;
            var top = screen.pages.getTopLeft(.active);
            while (!terminal.Cell.hasTextAny(top.cells(.all))) {
                top = top.down(1) orelse break;
            }
            try out.selection(screen, top, bottom);
        } else {
            // The job's rows that are still on screen.
            const top = if (job_top.before(active_top)) active_top else job_top;
            try out.selection(primary, top, active_bottom);
        }

        var rows: std.ArrayList(u64) = .empty;
        defer rows.deinit(alloc);
        var it = active_top.rowIterator(.right_down, null);
        while (it.next()) |row| try rows.append(alloc, rowHash(row));
        const rows_owned = try rows.toOwnedSlice(alloc);
        errdefer alloc.free(rows_owned);

        const tracked = try pages.trackPin(active_top);
        return .{
            .output = try out.list.toOwnedSlice(alloc),
            .active_top = tracked,
            .rows = rows_owned,
        };
    }

    pub fn deinit(self: *JobScreen, alloc: Allocator, t: *Terminal) void {
        alloc.free(self.output);
        alloc.free(self.rows);
        if (t.screens.get(.primary)) |primary| primary.pages.untrackPin(self.active_top);
        self.* = undefined;
    }

    /// The first primary row the job changed or added since `take`, or
    /// null if there is none. After the primary screen was cleared with
    /// its history, the top of what's left.
    fn newOutput(self: *const JobScreen, primary: *const Screen) ?Pin {
        if (self.active_top.garbage) return primary.pages.getTopLeft(.screen);
        var p = self.active_top.*;
        p.x = 0;
        for (self.rows) |hash| {
            if (rowHash(p) != hash) return p;
            p = p.down(1) orelse return null;
        }
        return p;
    }
};

/// The recent output of the primary screen as VT, ending above the cursor
/// row (the live prompt, which the restored shell prints again). With
/// `job`, that is the job's snapshot followed by what the job printed
/// since (at most a screen); otherwise up to two screens of rows. Returns
/// null when there is nothing to show.
pub fn dump(alloc: Allocator, t: *Terminal, job: ?*const JobScreen) !?[:0]u8 {
    const primary = t.screens.get(.primary) orelse return null;
    const screen_rows: usize = primary.pages.rows;
    var out: Pieces = .{ .alloc = alloc };
    defer out.deinit();

    var bottom_: ?Pin = primary.cursor.page_pin.up(1);
    if (bottom_) |*b| b.x = primary.pages.cols - 1;

    if (job) |j| {
        try out.raw(j.output);
        if (bottom_) |bottom| if (j.newOutput(primary)) |from| {
            if (!bottom.before(from)) {
                const limit = Pieces.topOf(bottom, screen_rows);
                try out.selection(primary, if (from.before(limit)) limit else from, bottom);
            }
        };
    } else if (bottom_) |bottom| {
        try out.rows(primary, bottom, screen_rows * 2);
    }

    if (out.list.items.len == 0) return null;
    return try out.list.toOwnedSliceSentinel(alloc, 0);
}

/// VT output built from pieces, with `separator` between non-empty ones.
const Pieces = struct {
    alloc: Allocator,
    list: std.ArrayList(u8) = .empty,

    fn deinit(self: *Pieces) void {
        self.list.deinit(self.alloc);
    }

    fn raw(self: *Pieces, data: []const u8) !void {
        if (data.len == 0) return;
        if (self.list.items.len > 0) try self.list.appendSlice(self.alloc, separator);
        try self.list.appendSlice(self.alloc, data);
    }

    /// Up to `n` rows ending with the row of `end`.
    fn rows(self: *Pieces, screen: *const Screen, end: Pin, n: usize) !void {
        try self.selection(screen, topOf(end, n), end);
    }

    /// The start of the first of `n` rows ending with the row of `end`.
    fn topOf(end: Pin, n: usize) Pin {
        var top = switch (end.upOverflow(n - 1)) {
            .offset => |v| v,
            .overflow => |v| v.end,
        };
        top.x = 0;
        return top;
    }

    fn selection(self: *Pieces, screen: *const Screen, top: Pin, bottom: Pin) !void {
        var t = top;
        t.x = 0;
        var b = bottom;
        b.x = screen.pages.cols - 1;

        var aw: std.Io.Writer.Allocating = .init(self.alloc);
        defer aw.deinit();
        var formatter: terminal.formatter.ScreenFormatter = .init(screen, .{
            .emit = .vt,
            .unwrap = true,
            .trim = true,
        });
        formatter.content = .{ .selection = terminal.Selection.init(t, b, false) };
        try formatter.format(&aw.writer);
        try self.raw(aw.written());
    }
};

/// Identifies the text of a row, to tell whether it changed.
fn rowHash(row: Pin) u64 {
    var hasher: std.hash.Wyhash = .init(0);
    for (row.cells(.all)) |cell| {
        const cp: u32 = cell.codepoint();
        hasher.update(std.mem.asBytes(&cp));
    }
    return hasher.final();
}

const testing = std.testing;

/// Expected output: `pieces` joined with `separator`.
fn expectPieces(actual: ?[:0]const u8, pieces: []const []const u8) !void {
    const expected = try std.mem.join(testing.allocator, separator, pieces);
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, actual orelse "");
}

const Fixture = struct {
    t: Terminal,
    stream: terminal.TerminalStream,
    tracker: CommandTracker = .{},

    fn init(self: *Fixture) !void {
        self.* = .{
            .t = try .init(testing.io, testing.allocator, .{ .cols = 20, .rows = 5 }),
            .stream = undefined,
        };
        self.stream = self.t.vtStream();
    }

    fn deinit(self: *Fixture) void {
        self.stream.deinit();
        self.t.deinit(testing.allocator);
    }

    fn write(self: *Fixture, data: []const u8) void {
        self.stream.nextSlice(data);
    }

    /// The shell runs `cmd`: prompt marks, then C on the next line.
    fn run(self: *Fixture, cmd: []const u8) !void {
        self.write("\x1b]133;A\x07% \x1b]133;B\x07");
        self.write(cmd);
        self.write("\r\n");
        self.tracker.commandStart(&self.t);
        try self.t.semanticPrompt(.init(.end_input_start_output));
    }

    fn take(self: *Fixture) !JobScreen {
        return try .take(testing.allocator, &self.t, self.tracker.outputStart());
    }

    fn output(self: *Fixture, job: ?*const JobScreen) !?[:0]u8 {
        return try dump(testing.allocator, &self.t, job);
    }
};

test "dump without a job: two screens above the cursor row" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    for (0..12) |i| {
        var buf: [8]u8 = undefined;
        f.write(try std.fmt.bufPrint(&buf, "l{d}\r\n", .{i}));
    }
    f.write("% ");
    const out = try f.output(null);
    defer if (out) |o| testing.allocator.free(o);
    try expectPieces(out, &.{"l2\r\nl3\r\nl4\r\nl5\r\nl6\r\nl7\r\nl8\r\nl9\r\nl10\r\nl11"});
}

test "job on the alternate screen keeps its last screen" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.write("old\r\n");
    try f.run("claude");
    f.write("\x1b[?1049h\x1b[H\x1b[2JUI one\r\nUI \x1b[1mtwo\x1b[0m");

    var job = try f.take();
    defer job.deinit(testing.allocator, &f.t);

    // Hung up: leaves the alternate screen and prints a hint.
    f.write("\x1b[?1049lResume with:\r\nclaude --resume x\r\n% ");
    const out = try f.output(&job);
    defer if (out) |o| testing.allocator.free(o);
    try expectPieces(out, &.{
        "old\r\n% claude",
        "UI one\r\nUI \x1b[0m\x1b[1mtwo\x1b[0m",
        "Resume with:\r\nclaude --resume x",
    });
}

test "inline job keeps its last screen and drops its earlier rows" {
    // Like omp: draws on the primary screen, marks its own messages with
    // OSC 133, and erases its editor and status line on exit.
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.write("old\r\n");
    try f.run("omp");
    f.write("t1\r\nt2\r\n");
    f.tracker.commandStart(&f.t);
    f.write("you: hi\r\n");
    f.tracker.commandEnd(&f.t);
    f.write("t3\r\nt4\r\nt5\r\nt6\r\n> input\r\nstatus\x1b[1A\x1b[3G");

    var job = try f.take();
    defer job.deinit(testing.allocator, &f.t);

    f.write("\r\x1b[Jomp --resume x\r\n% ");
    const out = try f.output(&job);
    defer if (out) |o| testing.allocator.free(o);
    try expectPieces(out, &.{
        "old\r\n% omp",
        "t4\r\nt5\r\nt6\r\n> input\r\nstatus",
        "omp --resume x",
    });
}

test "inline job that leaves its screen adds nothing after it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.run("top");
    f.write("a\r\nb");

    var job = try f.take();
    defer job.deinit(testing.allocator, &f.t);

    f.write("\r\n% ");
    const out = try f.output(&job);
    defer if (out) |o| testing.allocator.free(o);
    try expectPieces(out, &.{ "% top", "a\r\nb" });
}

test "inline job that clears the screen and history" {
    inline for (.{ "\x1b[H\x1b[2J", "\x1b[H\x1b[2J\x1b[3J" }) |clear| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        f.write("old\r\n");
        try f.run("claude");
        f.write("ui1\r\nui2\r\nui3");

        var job = try f.take();
        defer job.deinit(testing.allocator, &f.t);

        f.write(clear ++ "Resume\r\nclaude --resume x\r\n% ");
        const out = try f.output(&job);
        defer if (out) |o| testing.allocator.free(o);
        try expectPieces(out, &.{
            "old\r\n% claude",
            "ui1\r\nui2\r\nui3",
            "Resume\r\nclaude --resume x",
        });
    }
}

test "job without shell integration" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.write("% vim\r\n\x1b[?1049hfile");

    var job = try f.take();
    defer job.deinit(testing.allocator, &f.t);

    f.write("\x1b[?1049l% ");
    const out = try f.output(&job);
    defer if (out) |o| testing.allocator.free(o);
    try expectPieces(out, &.{ "% vim", "file" });
}

test "CommandTracker: only the outermost command counts" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.write("x\r\n");
    try f.run("omp");
    f.write("out\r\n");
    f.tracker.commandStart(&f.t);
    f.tracker.commandEnd(&f.t);
    const start = f.tracker.outputStart().?;
    const pages = &f.t.screens.active.pages;
    try testing.expectEqual(
        @as(?terminal.point.Point, .{ .screen = .{ .y = 2 } }),
        pages.pointFromPin(.screen, start),
    );

    // The shell ends the command.
    f.tracker.commandEnd(&f.t);
    try testing.expect(f.tracker.outputStart() == null);
    try testing.expectEqual(@as(u32, 0), f.tracker.depth);

    // A D without a C (the shell's first prompt) is ignored.
    f.tracker.commandEnd(&f.t);
    try testing.expectEqual(@as(u32, 0), f.tracker.depth);
}
