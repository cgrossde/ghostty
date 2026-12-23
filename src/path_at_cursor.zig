//! Finds file paths in terminal output by asking the file system. A regex
//! can't tell where a path containing spaces starts or ends, such as
//! "see 2 - Areas/43 Software & Websites/Tool.md for details".

const std = @import("std");

/// How many word starts before the cursor and word ends after it to try.
/// This bounds the number of file system lookups.
const max_words = 16;

/// A byte range, end exclusive.
pub const Range = struct { start: usize, end: usize };

/// Returns the longest range of `line` that contains the byte at `cursor`,
/// starts and ends at a word boundary, and exists according to
/// `ctx.exists(path) !bool`. `line` must be a single line.
pub fn find(
    line: []const u8,
    cursor: usize,
    boundaries: []const u21,
    ctx: anytype,
) !?Range {
    if (cursor >= line.len) return null;

    // The last `max_words` starts, as a ring buffer.
    var starts: [max_words]usize = undefined;
    var starts_total: usize = 0;
    // The first `max_words` ends, nearest first.
    var ends: [max_words]usize = undefined;
    var ends_len: usize = 0;

    var i: usize = 0;
    var prev: u21 = ' ';
    while (true) {
        const cp, const cp_len = codepointAt(line, i);
        if (i > cursor and !isBlank(prev) and
            (isBoundary(boundaries, prev) or endsWord(line, i, boundaries)))
        {
            ends[ends_len] = i;
            ends_len += 1;
            if (ends_len == ends.len) break;
        }
        if (i >= line.len) break;
        if (i <= cursor and !isBlank(cp) and isBoundary(boundaries, prev)) {
            starts[starts_total % max_words] = i;
            starts_total += 1;
        }
        prev = cp;
        i += cp_len;
    }

    var best: ?Range = null;
    for (starts_total -| max_words..starts_total) |n| {
        const start = starts[n % max_words];

        // Everything past the first directory depends on that directory,
        // so a single lookup rules out most starts.
        const dir_end: usize = if (std.mem.indexOfScalarPos(
            u8,
            line,
            start + 1,
            '/',
        )) |slash| slash + 1 else line.len + 1;
        var dir_exists: ?bool = null;

        var e = ends_len;
        while (e > 0) {
            e -= 1;
            const end = ends[e];
            if (best) |b| if (end - start <= b.end - b.start) break;
            if (end >= dir_end) {
                if (dir_exists == null) {
                    dir_exists = try ctx.exists(line[start..dir_end]);
                }
                if (!dir_exists.?) continue;
            }
            if (try ctx.exists(line[start..end])) {
                best = .{ .start = start, .end = end };
                break;
            }
        }
    }

    return best;
}

/// Whether a word can end before `i`: at the end of the line, before a
/// boundary, or before sentence punctuation followed by either.
fn endsWord(line: []const u8, i: usize, boundaries: []const u21) bool {
    var rest = i;
    while (rest < line.len and
        std.mem.indexOfScalar(u8, ".!?", line[rest]) != null) rest += 1;
    if (rest >= line.len) return true;
    return isBoundary(boundaries, codepointAt(line, rest)[0]);
}

fn isBlank(cp: u21) bool {
    return cp == ' ' or cp == '\t' or cp == 0;
}

fn isBoundary(boundaries: []const u21, cp: u21) bool {
    return isBlank(cp) or std.mem.indexOfScalar(u21, boundaries, cp) != null;
}

/// The codepoint at `i` and its length. Invalid UTF-8 counts as one byte.
fn codepointAt(line: []const u8, i: usize) struct { u21, usize } {
    if (i >= line.len) return .{ 0, 1 };
    const invalid: struct { u21, usize } = .{ std.unicode.replacement_character, 1 };
    const len = std.unicode.utf8ByteSequenceLength(line[i]) catch return invalid;
    if (i + len > line.len) return invalid;
    const cp = std.unicode.utf8Decode(line[i..][0..len]) catch return invalid;
    return .{ cp, len };
}

const TestFiles = struct {
    paths: []const []const u8,
    lookups: usize = 0,

    fn exists(self: *TestFiles, path: []const u8) !bool {
        self.lookups += 1;
        const trimmed = std.mem.trimEnd(u8, path, "/");
        for (self.paths) |p| if (std.mem.eql(u8, p, trimmed)) return true;
        return false;
    }
};

test find {
    const testing = std.testing;
    const boundaries = &@import("terminal/selection_codepoints.zig").default_word_boundaries;
    const note = "2 - Areas/40-49 Engineering/43 Software & Websites/Fotokalender-Tool.md";
    const paths: []const []const u8 = &.{
        "2 - Areas",
        note,
        "Software",
        "README.md",
        "My Notes.md",
        "src",
        "src/main.zig",
        "Report (1).pdf",
        "/tmp",
        "/tmp/a b",
        "Büro/Übersicht 1.md",
        "Büro",
    };

    // `at` marks the cursor by naming text it is on.
    const cases = [_]struct { line: []const u8, at: []const u8, want: ?[]const u8 }{
        // Every part of a path with spaces finds the whole path.
        .{ .line = "- How to use it: " ++ note ++ " covers where", .at = "2 -", .want = note },
        .{ .line = "- How to use it: " ++ note ++ " covers where", .at = "- Areas", .want = note },
        .{ .line = "- How to use it: " ++ note ++ " covers where", .at = " Software", .want = note },
        .{ .line = "- How to use it: " ++ note ++ " covers where", .at = "Tool.md", .want = note },
        .{ .line = "- How to use it: " ++ note ++ " covers where", .at = "covers", .want = null },
        .{ .line = "see " ++ note ++ ".", .at = "Tool", .want = note },
        .{ .line = "(README.md)", .at = "README", .want = "README.md" },
        .{ .line = "Read README.md...", .at = "README", .want = "README.md" },
        .{ .line = "open \"My Notes.md\" now", .at = "Notes", .want = "My Notes.md" },
        .{ .line = "src/main.zig:12:5: error", .at = "main", .want = "src/main.zig" },
        .{ .line = "got Report (1).pdf here", .at = "1", .want = "Report (1).pdf" },
        .{ .line = "/tmp/a b is a folder", .at = "a b", .want = "/tmp/a b" },
        .{ .line = "in Büro/Übersicht 1.md steht", .at = "bersicht", .want = "Büro/Übersicht 1.md" },
        .{ .line = "nothing to see", .at = "to", .want = null },
    };
    for (cases) |case| {
        const cursor = std.mem.indexOf(u8, case.line, case.at).?;
        var files: TestFiles = .{ .paths = paths };
        const range = try find(case.line, cursor, boundaries, &files);
        if (case.want) |want| {
            const r = range orelse return error.TestExpectedPath;
            try testing.expectEqualStrings(want, case.line[r.start..r.end]);
        } else try testing.expect(range == null);
    }

    // Out of range, and bounded work on a long line.
    var files: TestFiles = .{ .paths = paths };
    try testing.expect(try find("src", 3, boundaries, &files) == null);
    var long: [5000]u8 = undefined;
    for (&long, 0..) |*ch, i| ch.* = "word "[i % 5];
    try testing.expect(try find(&long, 2500, boundaries, &files) == null);
    try testing.expect(files.lookups <= max_words * max_words);
}
