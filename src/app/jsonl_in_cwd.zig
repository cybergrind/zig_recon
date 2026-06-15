//! jsonl_in_cwd.zig — locate a session JSONL within an encoded-cwd directory
//! (PLAN.md §3.2 step 8; port of the FASM oracle `src/app/jsonl_in_cwd.inc`).
//!
//! Claude encodes a cwd into a projects subdirectory name by replacing every
//! '/' and '.' with '-'. Two strategies live here:
//!
//!   - findRecentJsonlInCwd — newest *.jsonl in the encoded-cwd dir, excluding
//!     filenames whose stem appears in a "claimed" list, with a full
//!     nanosecond mtime tie-break (jsonl_in_cwd.inc:5-6). There is deliberately
//!     NO mtime-newest fallback beyond this scan (PLAN.md §3.2 step 8).
//!   - findJsonlByPidStart — pick the *.jsonl whose first-line timestamp is
//!     closest to a pid's wall-clock start, within JSONL_PID_TOLERANCE seconds
//!     (anchors a transcript to the pid that created it).
//!
//! Layer: depends on os/env.zig (homeDir), os/sys.zig (open/close/getdents64/
//! stat) and app/jsonl_first_ts.zig (firstLineTimestamp).

const std = @import("std");
const sys = @import("../os/sys.zig");
const env = @import("../os/env.zig");
const jsonl_first_ts = @import("jsonl_first_ts.zig");

/// linux_dirent64 field offsets (shared with jsonl_locate.inc).
const DENT_RECLEN_OFF: usize = 16;
const DENT_NAME_OFF: usize = 19;
/// getdents64 read buffer size (jsonl_in_cwd.inc:112).
const DENTBUF_BYTES: usize = 8192;
/// struct stat mtime field offsets (jsonl_in_cwd.inc:5-6).
const STAT_MTIME_OFFSET: usize = 88;
const STAT_MTIME_NS_OFFSET: usize = 96;
const STAT_BUF_BYTES: usize = 144;
/// Scratch frame for the directory path (jsonl_in_cwd.inc:67).
const DIR_FRAME: usize = 1024;
/// Fixed projects-root suffix appended to $HOME (_seg_proj2).
const SEG_PROJ = "/.claude/projects/";
/// Filename extension matched on each candidate (_seg_jsonl2).
const SEG_JSONL = ".jsonl";
/// Bytes per claimed-list slot: a UUID stem, NUL-padded (jsonl_in_cwd.inc:46).
pub const CLAIM_SLOT: usize = 40;
/// Max |first-ts − pid_start| accepted by the pid-anchored search, in seconds
/// (jsonl_in_cwd.inc:326).
const JSONL_PID_TOLERANCE: i64 = 300;

/// Result of the locate functions: `len` = bytes written into the caller's
/// `out` buffer (excluding the trailing NUL the function also writes); `err`
/// mirrors the oracle's r8 (0/-1).
pub const Result = struct {
    len: usize = 0,
    err: bool = false,
};

/// encodeCwd(src, dst) — copy `src` into `dst`, replacing every '/' and '.'
/// with '-' (jsonl_in_cwd.inc:10). Copies at most `dst.len` bytes; returns the
/// number written.
pub fn encodeCwd(src: []const u8, dst: []u8) usize {
    const n = @min(src.len, dst.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const c = src[i];
        dst[i] = if (c == '/' or c == '.') '-' else c;
    }
    return n;
}

/// Build "$HOME/.claude/projects/<encoded_cwd>/" into `dir`, returning its
/// length (without the trailing NUL) or null on a HOME miss. The result is
/// NUL-terminated at `dir[len]`. Shared by both locate functions
/// (jsonl_in_cwd.inc:66-94, 343-370).
fn buildDirPath(cwd: []const u8, dir: []u8) ?usize {
    // Reserve room for SEG_PROJ + the trailing '/' + NUL beyond the encoded cwd.
    const home = env.homeDir(dir[0 .. DIR_FRAME - SEG_PROJ.len - 64]);
    if (!home.found) return null;
    var len = home.len;
    @memcpy(dir[len..][0..SEG_PROJ.len], SEG_PROJ);
    len += SEG_PROJ.len;
    // encode_cwd into the remaining space, reserving 64 bytes (inc:87).
    len += encodeCwd(cwd, dir[len .. DIR_FRAME - 64]);
    dir[len] = '/';
    len += 1;
    dir[len] = 0;
    return len;
}

/// Iterate the *.jsonl entries of the open directory `dir_fd`, calling `cb` with
/// each filename. `cb` returns a value the caller accumulates. Skips entries
/// that start with '.' and names not ending in ".jsonl" (longer than the
/// extension). Returns false on a getdents error before end-of-directory.
fn forEachJsonl(dir_fd: sys.fd_t, comptime Ctx: type, ctx: *Ctx, comptime cb: fn (*Ctx, []const u8) void) void {
    var dentbuf: [DENTBUF_BYTES]u8 align(8) = undefined;
    while (true) {
        const got = sys.getdents64(dir_fd, &dentbuf, DENTBUF_BYTES);
        if (got <= 0) return; // 0 = end, <0 = error
        const size: usize = @intCast(got);
        var cur: usize = 0;
        while (cur < size) {
            const rec = dentbuf[cur..];
            const reclen = std.mem.readInt(u16, rec[DENT_RECLEN_OFF..][0..2], .little);
            cur += reclen;

            const name_ptr = rec[DENT_NAME_OFF..];
            if (name_ptr[0] == '.') continue; // skip "." / ".." / hidden
            var name_len: usize = 0;
            while (name_ptr[name_len] != 0) name_len += 1;
            if (name_len <= SEG_JSONL.len) continue;
            const name = name_ptr[0..name_len];
            // tail must equal ".jsonl"
            if (!std.mem.eql(u8, name[name_len - SEG_JSONL.len ..], SEG_JSONL)) continue;
            cb(ctx, name);
        }
    }
}

/// True when `stem` exactly matches one of the `claimed` 40-byte slots: the
/// slot's first `stem.len` bytes equal `stem` AND the slot's next byte is NUL
/// (so equal-length, not a prefix) (jsonl_in_cwd.inc:163-202).
fn isClaimed(stem: []const u8, claimed: []const [CLAIM_SLOT]u8) bool {
    if (stem.len >= CLAIM_SLOT) return false;
    for (claimed) |slot| {
        if (std.mem.eql(u8, slot[0..stem.len], stem) and slot[stem.len] == 0) return true;
    }
    return false;
}

const RecentCtx = struct {
    dir: []const u8, // dir path incl trailing '/'
    claimed: []const [CLAIM_SLOT]u8,
    full_buf: [DIR_FRAME]u8 = undefined,
    best_name: [256]u8 = undefined,
    best_name_len: usize = 0,
    best_sec: i64 = 0,
    best_nsec: i64 = 0,
};

fn recentVisit(ctx: *RecentCtx, name: []const u8) void {
    const stem = name[0 .. name.len - SEG_JSONL.len];
    if (isClaimed(stem, ctx.claimed)) return;

    // build full path = dir + name (NUL-terminated)
    @memcpy(ctx.full_buf[0..ctx.dir.len], ctx.dir);
    @memcpy(ctx.full_buf[ctx.dir.len..][0..name.len], name);
    ctx.full_buf[ctx.dir.len + name.len] = 0;

    var statbuf: [STAT_BUF_BYTES]u8 align(8) = undefined;
    if (sys.stat(@ptrCast(&ctx.full_buf), &statbuf) < 0) return;
    const sec = std.mem.readInt(i64, statbuf[STAT_MTIME_OFFSET..][0..8], .little);
    const nsec = std.mem.readInt(i64, statbuf[STAT_MTIME_NS_OFFSET..][0..8], .little);

    // (sec,nsec) strictly greater than current best wins (inc:248-256).
    if (ctx.best_name_len != 0) {
        if (sec < ctx.best_sec) return;
        if (sec == ctx.best_sec and nsec <= ctx.best_nsec) return;
    }
    ctx.best_sec = sec;
    ctx.best_nsec = nsec;
    @memcpy(ctx.best_name[0..name.len], name);
    ctx.best_name_len = name.len;
}

/// findRecentJsonlInCwd(cwd, out, claimed) — newest *.jsonl in the encoded-cwd
/// directory, excluding any filename whose stem is in `claimed`
/// (jsonl_in_cwd.inc:48). On success `out` holds the full NUL-terminated path
/// and `Result.len` is its length; on a miss or syscall failure `Result.err` is
/// true. Pass an empty `claimed` slice to disable exclusion.
pub fn findRecentJsonlInCwd(cwd: []const u8, out: []u8, claimed: []const [CLAIM_SLOT]u8) Result {
    var dir: [DIR_FRAME]u8 = undefined;
    const dir_len = buildDirPath(cwd, &dir) orelse return .{ .err = true };

    const dir_raw = sys.open(@ptrCast(&dir), .{ .ACCMODE = .RDONLY }, 0);
    if (dir_raw < 0) return .{ .err = true };
    const dir_fd: sys.fd_t = @intCast(dir_raw);

    var ctx = RecentCtx{ .dir = dir[0..dir_len], .claimed = claimed };
    forEachJsonl(dir_fd, RecentCtx, &ctx, recentVisit);
    _ = sys.close(dir_fd);

    if (ctx.best_name_len == 0) return .{ .err = true };

    @memcpy(out[0..dir_len], dir[0..dir_len]);
    @memcpy(out[dir_len..][0..ctx.best_name_len], ctx.best_name[0..ctx.best_name_len]);
    const total = dir_len + ctx.best_name_len;
    out[total] = 0;
    return .{ .len = total };
}

const PidCtx = struct {
    dir: []const u8,
    pid_start: i64,
    full_buf: [DIR_FRAME]u8 = undefined,
    best_name: [256]u8 = undefined,
    best_name_len: usize = 0,
    best_delta: i64 = JSONL_PID_TOLERANCE + 1,
};

fn pidVisit(ctx: *PidCtx, name: []const u8) void {
    // build full path = dir + name (NUL-terminated)
    @memcpy(ctx.full_buf[0..ctx.dir.len], ctx.dir);
    @memcpy(ctx.full_buf[ctx.dir.len..][0..name.len], name);
    ctx.full_buf[ctx.dir.len + name.len] = 0;

    const r = jsonl_first_ts.firstLineTimestamp(@ptrCast(&ctx.full_buf));
    if (r.err) return;

    var delta: i64 = @as(i64, @intCast(r.epoch)) - ctx.pid_start;
    if (delta < 0) delta = -delta;
    if (delta > JSONL_PID_TOLERANCE) return;
    if (delta >= ctx.best_delta) return;

    ctx.best_delta = delta;
    @memcpy(ctx.best_name[0..name.len], name);
    ctx.best_name_len = name.len;
}

/// findJsonlByPidStart(cwd, out, pid_start) — among the *.jsonl in the
/// encoded-cwd directory, return the one whose first-line timestamp is closest
/// to `pid_start` (epoch seconds), requiring |delta| ≤ JSONL_PID_TOLERANCE
/// (jsonl_in_cwd.inc:328). Files with no parseable first line are ignored. On
/// success `out` holds the full NUL-terminated path; on a miss `Result.err` is
/// true.
pub fn findJsonlByPidStart(cwd: []const u8, out: []u8, pid_start: i64) Result {
    var dir: [DIR_FRAME]u8 = undefined;
    const dir_len = buildDirPath(cwd, &dir) orelse return .{ .err = true };

    const dir_raw = sys.open(@ptrCast(&dir), .{ .ACCMODE = .RDONLY }, 0);
    if (dir_raw < 0) return .{ .err = true };
    const dir_fd: sys.fd_t = @intCast(dir_raw);

    var ctx = PidCtx{ .dir = dir[0..dir_len], .pid_start = pid_start };
    forEachJsonl(dir_fd, PidCtx, &ctx, pidVisit);
    _ = sys.close(dir_fd);

    if (ctx.best_name_len == 0) return .{ .err = true };

    @memcpy(out[0..dir_len], dir[0..dir_len]);
    @memcpy(out[dir_len..][0..ctx.best_name_len], ctx.best_name[0..ctx.best_name_len]);
    const total = dir_len + ctx.best_name_len;
    out[total] = 0;
    return .{ .len = total };
}

// ── tests ─────────────────────────────────────────────────────────────────

const linux = std.os.linux;

fn mkdirIgnore(path: [*:0]const u8) void {
    _ = linux.syscall2(.mkdir, @intFromPtr(path), 0o755);
}

fn writeFile(path: [*:0]const u8, data: []const u8) void {
    const fd = sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    if (fd < 0) return;
    if (data.len > 0) _ = sys.write(@intCast(fd), data.ptr, data.len);
    _ = sys.close(@intCast(fd));
}

fn sleep5ms() void {
    var req = sys.timespec{ .sec = 0, .nsec = 5_000_000 };
    _ = sys.nanosleep(&req, null);
}

/// Build "$HOME<seg_dir>" NUL-terminated into `buf`, returning its length.
fn homePlus(seg: []const u8, buf: []u8) usize {
    const home = env.homeDir(buf[0 .. buf.len - seg.len - 1]);
    const len = home.len;
    @memcpy(buf[len..][0..seg.len], seg);
    buf[len + seg.len] = 0;
    return len + seg.len;
}

test "jsonl_in_cwd.find_excl" {
    // Port of tests/test_find_jsonl_excl.asm.
    const seg_dir = "/.claude/projects/-fastrecon-test-excl";
    const seg_cwd = "/fastrecon/test/excl";

    var dir_path: [256]u8 = undefined;
    var dlen = homePlus(seg_dir, &dir_path);
    mkdirIgnore(@ptrCast(&dir_path));
    // append "/" so we can concat names directly.
    dir_path[dlen] = '/';
    dlen += 1;
    dir_path[dlen] = 0;

    // create A/B/C with distinct mtimes.
    const names = [_][]const u8{ "A.jsonl", "B.jsonl", "C.jsonl" };
    var file_path: [512]u8 = undefined;
    const makeFile = struct {
        fn f(dp: []const u8, name: []const u8, fp: []u8) void {
            @memcpy(fp[0..dp.len], dp);
            @memcpy(fp[dp.len..][0..name.len], name);
            fp[dp.len + name.len] = 0;
            writeFile(@ptrCast(fp.ptr), "");
        }
    }.f;
    makeFile(dir_path[0..dlen], names[0], &file_path);
    sleep5ms();
    makeFile(dir_path[0..dlen], names[1], &file_path);
    sleep5ms();
    makeFile(dir_path[0..dlen], names[2], &file_path);

    defer {
        for (names) |name| {
            @memcpy(file_path[0..dlen], dir_path[0..dlen]);
            @memcpy(file_path[dlen..][0..name.len], name);
            file_path[dlen + name.len] = 0;
            _ = linux.syscall1(.unlink, @intFromPtr(&file_path));
        }
        // rmdir wants the path without the trailing '/'.
        dir_path[dlen - 1] = 0;
        _ = linux.syscall1(.rmdir, @intFromPtr(&dir_path));
    }

    var out: [1024]u8 = undefined;
    const empty_claims: []const [CLAIM_SLOT]u8 = &.{};

    // call#1: claimed=[] -> C.jsonl
    {
        const r = findRecentJsonlInCwd(seg_cwd, &out, empty_claims);
        try std.testing.expect(!r.err);
        try std.testing.expectEqualStrings("C.jsonl", out[r.len - 7 .. r.len]);
    }
    // call#2: claimed=[C] -> B.jsonl
    {
        var claims = [_][CLAIM_SLOT]u8{[_]u8{0} ** CLAIM_SLOT};
        claims[0][0] = 'C';
        const r = findRecentJsonlInCwd(seg_cwd, &out, claims[0..1]);
        try std.testing.expect(!r.err);
        try std.testing.expectEqualStrings("B.jsonl", out[r.len - 7 .. r.len]);
    }
    // call#3: claimed=[B,C] -> A.jsonl
    {
        var claims = [_][CLAIM_SLOT]u8{ [_]u8{0} ** CLAIM_SLOT, [_]u8{0} ** CLAIM_SLOT };
        claims[0][0] = 'B';
        claims[1][0] = 'C';
        const r = findRecentJsonlInCwd(seg_cwd, &out, claims[0..2]);
        try std.testing.expect(!r.err);
        try std.testing.expectEqualStrings("A.jsonl", out[r.len - 7 .. r.len]);
    }
    // call#4: claimed=[A,B,C] -> err
    {
        var claims = [_][CLAIM_SLOT]u8{ [_]u8{0} ** CLAIM_SLOT, [_]u8{0} ** CLAIM_SLOT, [_]u8{0} ** CLAIM_SLOT };
        claims[0][0] = 'A';
        claims[1][0] = 'B';
        claims[2][0] = 'C';
        const r = findRecentJsonlInCwd(seg_cwd, &out, claims[0..3]);
        try std.testing.expect(r.err);
    }
}

test "jsonl_in_cwd.by_pid_start" {
    // Port of tests/test_jsonl_by_pid_start.asm.
    const seg_dir = "/.claude/projects/-fastrecon-test-pidanchor";
    const seg_cwd = "/fastrecon/test/pidanchor";

    var dir_path: [256]u8 = undefined;
    var dlen = homePlus(seg_dir, &dir_path);
    mkdirIgnore(@ptrCast(&dir_path));
    dir_path[dlen] = '/';
    dlen += 1;
    dir_path[dlen] = 0;

    const docA = "{\"type\":\"system\",\"timestamp\":\"2026-01-15T12:00:00.000Z\",\"content\":\"a\"}\n";
    const docB = "{\"type\":\"system\",\"timestamp\":\"2026-05-09T12:26:38.000Z\",\"content\":\"b\"}\n";
    const docC = "{\"type\":\"system\",\"timestamp\":\"2026-09-01T00:00:00.000Z\",\"content\":\"c\"}\n";
    const names = [_][]const u8{ "A.jsonl", "B.jsonl", "C.jsonl" };
    const docs = [_][]const u8{ docA, docB, docC };

    var file_path: [512]u8 = undefined;
    for (names, docs) |name, doc| {
        @memcpy(file_path[0..dlen], dir_path[0..dlen]);
        @memcpy(file_path[dlen..][0..name.len], name);
        file_path[dlen + name.len] = 0;
        writeFile(@ptrCast(&file_path), doc);
    }
    defer {
        for (names) |name| {
            @memcpy(file_path[0..dlen], dir_path[0..dlen]);
            @memcpy(file_path[dlen..][0..name.len], name);
            file_path[dlen + name.len] = 0;
            _ = linux.syscall1(.unlink, @intFromPtr(&file_path));
        }
        dir_path[dlen - 1] = 0;
        _ = linux.syscall1(.rmdir, @intFromPtr(&dir_path));
    }

    var out: [1024]u8 = undefined;
    // pid_start = 1778329600 (2s after B's first-ts) -> B.jsonl
    {
        const r = findJsonlByPidStart(seg_cwd, &out, 1778329600);
        try std.testing.expect(!r.err);
        try std.testing.expect(r.len > 0);
        try std.testing.expectEqualStrings("B.jsonl", out[r.len - 7 .. r.len]);
    }
    // pid_start nowhere near any file -> err
    {
        const r = findJsonlByPidStart(seg_cwd, &out, 1500000000);
        try std.testing.expect(r.err);
    }
}
