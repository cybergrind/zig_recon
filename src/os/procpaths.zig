//! procpaths.zig — /proc/{pid}/* helpers (PLAN.md §3.7, LAYER 2).
//!
//! Port target: the FASM oracle `src/os/proc_paths.inc`:
//!   pid_cwd               (proc_paths.inc:7-44)   -> pidCwd
//!   pid_start_epoch       (proc_paths.inc:46-271) -> pidStartEpoch
//!   pid_descend_to_claude (proc_paths.inc:273-442) -> pidDescendToClaude
//!
//! Built on the LAYER-0 `os/sys.zig` raw-syscall wrappers and `core/num.zig`
//! decimal parse/format primitives. Calling convention mirrors the rest of the
//! tree: the sys wrappers return a raw `isize` (negative = `-errno`, no Zig
//! error sets), and we fold the oracle's multi-register returns into small
//! result structs.

const std = @import("std");
const sys = @import("sys.zig");
const num = @import("../core/num.zig");
const linux = std.os.linux;

/// HZ is hardcoded to 100 (CONFIG_HZ_100, the Linux default for >= 99% of
/// distros), matching the oracle (proc_paths.inc:59).
const PID_STAT_HZ: u64 = 100;
/// /proc/{pid}/stat read buffer (proc_paths.inc:60).
const PID_STAT_BUF_BYTES: usize = 1024;
/// /proc/stat read buffer (proc_paths.inc:61).
const PROC_STAT_BUF_BYTES: usize = 16384;
/// /proc/{pid}/task/{pid}/children read buffer (proc_paths.inc:281).
const PD_CHILDREN_BUF: usize = 512;
/// /proc/{child}/comm read buffer (proc_paths.inc:282).
const PD_COMM_BUF: usize = 32;

/// Build "/proc/" + decimal(pid) + `suffix` (which must include its own NUL)
/// into `buf`, returning a NUL-terminated pointer. `buf` must be large enough:
/// 6 ("/proc/") + 20 (u64 digits) + suffix.len.
fn buildProcPath(buf: []u8, pid: u64, suffix: []const u8) [*:0]const u8 {
    var n: usize = 0;
    const prefix = "/proc/";
    @memcpy(buf[0..prefix.len], prefix);
    n += prefix.len;
    n += num.formatU64(buf[n..], pid);
    @memcpy(buf[n .. n + suffix.len], suffix);
    n += suffix.len;
    return @ptrCast(buf.ptr);
}

/// Result of `pidCwd`: `len` = bytes written into the caller's buffer (no
/// trailing NUL — readlink does not write one); `err` = 0 on success or the
/// negative `-errno` from readlink (proc_paths.inc:4).
pub const CwdResult = struct {
    len: usize = 0,
    err: isize = 0,
};

/// pidCwd — readlink("/proc/{pid}/cwd") into `out`, returning the byte count
/// (proc_paths.inc:7). No trailing NUL is written. On failure `err` holds the
/// negative `-errno` and `len` is 0.
pub fn pidCwd(pid: u64, out: []u8) CwdResult {
    var path: [32]u8 = undefined;
    const p = buildProcPath(&path, pid, "/cwd\x00");
    const rc = sys.readlink(p, out.ptr, out.len);
    if (rc < 0) return .{ .len = 0, .err = rc };
    return .{ .len = @intCast(rc), .err = 0 };
}

/// Result of `pidStartEpoch`: `epoch` = wall-clock start time in seconds;
/// `err` = 0 on success or -1 on any failure (proc_paths.inc:46).
pub const StartEpochResult = struct {
    epoch: u64 = 0,
    err: isize = 0,
};

/// Read the whole of `path` into `buf`, returning the byte count (>= 0) or a
/// negative -errno. Opens O_RDONLY, single read(), close().
fn slurpProc(path: [*:0]const u8, buf: []u8) isize {
    const fd = sys.open(path, .{ .ACCMODE = .RDONLY }, 0);
    if (fd < 0) return fd;
    const rc = sys.read(@intCast(fd), buf.ptr, buf.len);
    _ = sys.close(@intCast(fd));
    return rc;
}

/// pidStartEpoch — absolute wall-clock time the process was started, in epoch
/// seconds (proc_paths.inc:46). Combines /proc/{pid}/stat field 22 (starttime
/// in jiffies-since-boot) with /proc/stat's "btime" line:
///   result = btime + starttime / HZ.
/// On any failure (open/read/parse) `err == -1`.
pub fn pidStartEpoch(pid: u64) StartEpochResult {
    // ── /proc/{pid}/stat → starttime jiffies (field 22) ──
    var path: [32]u8 = undefined;
    const stat_path = buildProcPath(&path, pid, "/stat\x00");

    var stat_buf: [PID_STAT_BUF_BYTES]u8 = undefined;
    const n = slurpProc(stat_path, &stat_buf);
    if (n <= 0) return .{ .err = -1 };
    const data = stat_buf[0..@intCast(n)];

    // comm (field 2) can contain spaces and ')' — scan for the LAST ')'
    // (proc_paths.inc:113-126).
    var paren: ?usize = null;
    {
        var i: usize = data.len;
        while (i > 0) {
            i -= 1;
            if (data[i] == ')') {
                paren = i;
                break;
            }
        }
    }
    if (paren == null) return .{ .err = -1 };

    // Cursor sits just past ')'. Immediately after ')' we are positioned BEFORE
    // field 3 (state). starttime is field 22; consume 19 whitespace-separated
    // fields, then read the 20th (proc_paths.inc:128-164).
    var cur: usize = paren.? + 1;
    var fields_left: usize = 19;
    while (fields_left > 0) : (fields_left -= 1) {
        // skip whitespace
        while (cur < data.len and data[cur] == ' ') cur += 1;
        if (cur >= data.len) return .{ .err = -1 };
        // consume non-whitespace
        while (cur < data.len and data[cur] != ' ') cur += 1;
        if (cur >= data.len) return .{ .err = -1 };
    }
    // skip whitespace before starttime
    while (cur < data.len and data[cur] == ' ') cur += 1;
    if (cur >= data.len) return .{ .err = -1 };

    const st = num.parseU64(data[cur..]);
    if (st.consumed == 0) return .{ .err = -1 };
    const starttime_jiffies = st.value;

    // ── /proc/stat → btime line ──
    var proc_stat_buf: [PROC_STAT_BUF_BYTES]u8 = undefined;
    const bn = slurpProc("/proc/stat", &proc_stat_buf);
    if (bn <= 0) return .{ .err = -1 };
    const bdata = proc_stat_buf[0..@intCast(bn)];

    // scan for a newline-anchored "btime " token (first line allowed too)
    // (proc_paths.inc:201-235).
    const btime = blk: {
        var line: usize = 0;
        while (true) {
            const rest = bdata[line..];
            if (rest.len >= 6 and std.mem.eql(u8, rest[0..6], "btime ")) {
                const r = num.parseU64(rest[6..]);
                if (r.consumed == 0) return .{ .err = -1 };
                break :blk r.value;
            }
            // advance to next line start
            var j = line;
            while (j < bdata.len and bdata[j] != '\n') j += 1;
            if (j >= bdata.len) return .{ .err = -1 };
            line = j + 1;
        }
    };

    return .{ .epoch = btime + starttime_jiffies / PID_STAT_HZ, .err = 0 };
}

/// _pd_comm_is_claude — true if /proc/{pid}/comm begins with the 6 bytes
/// "claude" (proc_paths.inc:388).
fn commIsClaude(pid: u64) bool {
    var path: [32]u8 = undefined;
    const p = buildProcPath(&path, pid, "/comm\x00");
    var buf: [PD_COMM_BUF]u8 = undefined;
    const n = slurpProc(p, &buf);
    if (n < 6) return false;
    return std.mem.eql(u8, buf[0..6], "claude");
}

/// pidDescendToClaude — tmux reports `pane_pid` as the SHELL hosting the
/// foreground command, not the command itself. Walk
/// /proc/{pane_pid}/task/{pane_pid}/children (a single line of space-separated
/// child PIDs) and return the first whose /proc/{child}/comm starts with
/// "claude". If none match — or pane_pid doesn't exist — return `pane_pid`
/// unchanged (proc_paths.inc:273).
pub fn pidDescendToClaude(pane_pid: u64) u64 {
    // build "/proc/{pid}/task/{pid}/children"
    var path: [64]u8 = undefined;
    var n: usize = 0;
    const prefix = "/proc/";
    @memcpy(path[0..prefix.len], prefix);
    n += prefix.len;
    n += num.formatU64(path[n..], pane_pid);
    const task = "/task/";
    @memcpy(path[n .. n + task.len], task);
    n += task.len;
    n += num.formatU64(path[n..], pane_pid);
    const children = "/children\x00";
    @memcpy(path[n .. n + children.len], children);
    n += children.len;
    const p: [*:0]const u8 = @ptrCast(&path);

    var buf: [PD_CHILDREN_BUF]u8 = undefined;
    // The oracle reads PD_CHILDREN_BUF - 1 to leave room conceptually; we keep
    // the same cap (the parser is length-bounded regardless).
    const got = slurpProc(p, buf[0 .. PD_CHILDREN_BUF - 1]);
    if (got <= 0) return pane_pid;
    const data = buf[0..@intCast(got)];

    // iterate space/whitespace-separated decimal PIDs (proc_paths.inc:340-373).
    var cur: usize = 0;
    while (cur < data.len) {
        const c = data[cur];
        if (c == ' ' or c == '\n' or c == '\t') {
            cur += 1;
            continue;
        }
        const r = num.parseU64(data[cur..]);
        if (r.consumed == 0) return pane_pid;
        cur += r.consumed;
        if (commIsClaude(r.value)) return r.value;
    }
    return pane_pid;
}

// ── tests ────────────────────────────────────────────────────────────────────

test "procpaths.cwd" {
    // Port of tests/test_pid_cwd.asm: pidCwd(getpid()) must match a direct
    // readlink of /proc/self/cwd, both length and bytes.
    var refbuf: [1024]u8 = undefined;
    const ref_rc = sys.readlink("/proc/self/cwd", &refbuf, refbuf.len);
    try std.testing.expect(ref_rc > 0);
    const ref_len: usize = @intCast(ref_rc);

    const pid: u64 = @intCast(linux.getpid());
    var outbuf: [1024]u8 = undefined;
    const r = pidCwd(pid, &outbuf);
    try std.testing.expectEqual(@as(isize, 0), r.err);
    try std.testing.expectEqual(ref_len, r.len);
    try std.testing.expectEqualSlices(u8, refbuf[0..ref_len], outbuf[0..r.len]);
}

test "procpaths.descend" {
    // Port of tests/test_pid_descend.asm: descend(self) == self (the test
    // process has no "claude" child); a bogus pid returns the input unchanged.
    const pid: u64 = @intCast(linux.getpid());
    try std.testing.expectEqual(pid, pidDescendToClaude(pid));

    const bogus: u64 = 0x7FFFFFFE;
    try std.testing.expectEqual(bogus, pidDescendToClaude(bogus));
}

test "procpaths.start_epoch" {
    // Port of tests/test_pid_start_epoch.asm: start epoch of self must be in
    // [1700000000, now]; a bogus pid must report err < 0.
    var ts: sys.timespec = undefined;
    try std.testing.expectEqual(@as(isize, 0), sys.clock_gettime(.REALTIME, &ts));
    const now: u64 = @intCast(ts.sec);

    const pid: u64 = @intCast(linux.getpid());
    const r = pidStartEpoch(pid);
    try std.testing.expectEqual(@as(isize, 0), r.err);
    try std.testing.expect(r.epoch > 1700000000);
    try std.testing.expect(r.epoch <= now);

    const bogus = pidStartEpoch(0x7FFFFFFE);
    try std.testing.expect(bogus.err < 0);
}
