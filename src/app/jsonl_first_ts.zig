//! jsonl_first_ts.zig — epoch of the JSONL's earliest timestamped line
//! (PLAN.md §3; port of the FASM oracle `src/app/jsonl_first_ts.inc`).
//!
//! Used to anchor a JSONL transcript to the claude pid that created it. Some
//! sessions begin with a `permission-mode` line that carries no timestamp, so
//! we read the head of the file (up to JFT_BUF_BYTES) and scan up to
//! JFT_MAX_LINES lines, returning the epoch of the first line that has a
//! top-level "timestamp".
//!
//! Layer: depends on core/json.zig (findKey), os/sys.zig (open/read/close) and
//! app/timefmt.zig (iso8601ToEpoch).

const std = @import("std");
const json = @import("../core/json.zig");
const sys = @import("../os/sys.zig");
const timefmt = @import("timefmt.zig");

/// Bytes of the file head read in one shot (jsonl_first_ts.inc:8).
const JFT_BUF_BYTES: usize = 4096;
/// Maximum number of leading lines scanned for a "timestamp" (inc:9).
const JFT_MAX_LINES: usize = 32;

/// Result of `firstLineTimestamp`: the epoch and an error flag mirroring the
/// oracle's (rax = epoch, rcx = 0/-1) split. `err == true` means no timestamped
/// line was found (open failure, empty/short read, or all lines missing it).
pub const Result = struct {
    epoch: u64 = 0,
    err: bool = false,
};

/// firstLineTimestamp(path) — epoch of the first timestamped JSONL line
/// (jsonl_first_ts.inc:13). Reads up to JFT_BUF_BYTES bytes, splits on '\n',
/// and for each of up to JFT_MAX_LINES lines extracts the top-level
/// "timestamp" string. The first line whose quoted value is at least 19 bytes
/// (a full "YYYY-MM-DDTHH:MM:SS" prefix) is converted to epoch via
/// iso8601ToEpoch. Returns `{ .err = true }` when none qualifies.
pub fn firstLineTimestamp(path: [*:0]const u8) Result {
    const fd_raw = sys.open(path, .{ .ACCMODE = .RDONLY }, 0);
    if (fd_raw < 0) return .{ .err = true }; // .err_open
    const fd: sys.fd_t = @intCast(fd_raw);

    var buf: [JFT_BUF_BYTES]u8 = undefined;
    const n = sys.read(fd, &buf, JFT_BUF_BYTES);
    _ = sys.close(fd);
    if (n <= 0) return .{ .err = true }; // .err_buf (read error or EOF)

    const data = buf[0..@intCast(n)];
    var line_start: usize = 0;
    var lines_left: usize = JFT_MAX_LINES;

    while (line_start < data.len and lines_left > 0) : (lines_left -= 1) {
        // Find this line's end (next '\n' or buf end).
        var line_end = line_start;
        while (line_end < data.len and data[line_end] != '\n') line_end += 1;

        const line = data[line_start..line_end];
        if (json.findKey(line, 0, "timestamp")) |val| {
            // Value must be a quoted string of inner length >= 19
            // (jsonl_first_ts.inc:70-80).
            if (val.len >= 2 and val[0] == '"' and val[val.len - 1] == '"') {
                const inner = val[1 .. val.len - 1];
                if (inner.len >= 19) {
                    return .{ .epoch = timefmt.iso8601ToEpoch(inner) };
                }
            }
        }

        // Advance to the start of the next line, one past the '\n'.
        if (line_end >= data.len) break;
        line_start = line_end + 1;
    }

    return .{ .err = true }; // .err_buf — no timestamped line found
}

// ── tests ─────────────────────────────────────────────────────────────────

const linux = std.os.linux;

fn writeFixture(path: [*:0]const u8, data: []const u8) !void {
    const fd_raw = sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try std.testing.expect(fd_raw >= 0);
    const fd: sys.fd_t = @intCast(fd_raw);
    if (data.len > 0) _ = sys.write(fd, data.ptr, data.len);
    _ = sys.close(fd);
}

fn unlinkPath(path: [*:0]const u8) void {
    _ = linux.syscall1(.unlink, @intFromPtr(path));
}

test "jsonl_first_ts.first" {
    // Port of tests/test_jsonl_first_ts.asm.
    const path: [*:0]const u8 = "/tmp/test_jsonl_first_ts.jsonl";
    const doc =
        "{\"type\":\"system\",\"timestamp\":\"2026-01-15T12:00:00.000Z\",\"content\":\"hello\"}\n" ++
        "{\"type\":\"user\",\"timestamp\":\"2026-02-20T08:00:00.000Z\",\"message\":{}}\n";
    try writeFixture(path, doc);
    defer unlinkPath(path);

    {
        const r = firstLineTimestamp(path);
        try std.testing.expect(!r.err);
        try std.testing.expectEqual(@as(u64, 1768478400), r.epoch);
    }

    // First line lacks "timestamp" (permission-mode) -> use the second line.
    const path_pm: [*:0]const u8 = "/tmp/test_jsonl_first_ts_pm.jsonl";
    const doc_pm =
        "{\"type\":\"permission-mode\",\"permissionMode\":\"default\",\"sessionId\":\"abc\"}\n" ++
        "{\"type\":\"system\",\"timestamp\":\"2026-01-15T12:00:00.000Z\",\"content\":\"x\"}\n";
    try writeFixture(path_pm, doc_pm);
    defer unlinkPath(path_pm);
    {
        const r = firstLineTimestamp(path_pm);
        try std.testing.expect(!r.err);
        try std.testing.expectEqual(@as(u64, 1768478400), r.epoch);
    }

    // Bogus path -> err.
    {
        const r = firstLineTimestamp("/tmp/this/path/does/not/exist/yz");
        try std.testing.expect(r.err);
    }

    // Empty file -> err (no first line).
    const empty: [*:0]const u8 = "/tmp/test_jsonl_first_ts_empty.jsonl";
    try writeFixture(empty, "");
    defer unlinkPath(empty);
    {
        const r = firstLineTimestamp(empty);
        try std.testing.expect(r.err);
    }
}
