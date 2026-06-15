//! jsonl_locate.zig — find a session JSONL by sessionId (PLAN.md §3.2 step 8,
//! §3.8; port of the FASM oracle `src/app/jsonl_locate.inc`).
//!
//! A transcript lives at ~/.claude/projects/<encoded-cwd>/<session_id>.jsonl,
//! but the <encoded-cwd> segment is not known for a given session, so we walk
//! every immediate subdirectory of ~/.claude/projects/ via getdents64 and probe
//! each for "<session_id>.jsonl" with an open(O_RDONLY).
//!
//! Layer: depends on os/env.zig (homeDir) and os/sys.zig (open/close/getdents64).

const std = @import("std");
const sys = @import("../os/sys.zig");
const env = @import("../os/env.zig");

/// linux_dirent64 field offsets (jsonl_locate.inc:7-11).
const DENT_RECLEN_OFF: usize = 16;
const DENT_NAME_OFF: usize = 19;
/// getdents64 read buffer size (inc:11).
const DENTBUF_BYTES: usize = 8192;
/// Scratch frame for the base path "$HOME/.claude/projects/" (inc:21).
const PATH_FRAME: usize = 1024;
/// Fixed projects-root suffix appended to $HOME (inc:48, _seg_proj).
const SEG_PROJ = "/.claude/projects/";
/// Filename extension probed in each subdirectory (inc:140, _seg_jsonl).
const SEG_JSONL = ".jsonl";

/// Result of `findJsonlPath`: `len` = bytes written into the caller's `out`
/// buffer (excluding the trailing NUL the function also writes), and an error
/// flag mirroring the oracle's r8 (0/-1). `err == true` means HOME was
/// unavailable, the projects dir could not be opened, or no subdirectory held
/// the file.
pub const Result = struct {
    len: usize = 0,
    err: bool = false,
};

/// findJsonlPath(uuid, out) — locate "<uuid>.jsonl" under any immediate
/// subdirectory of ~/.claude/projects/ (jsonl_locate.inc:24). On success `out`
/// holds the full NUL-terminated path and `Result.len` is its length; on a miss
/// or any syscall failure `Result.err` is true.
pub fn findJsonlPath(uuid: []const u8, out: []u8) Result {
    // --- build base path: HOME + "/.claude/projects/" ---
    var base: [PATH_FRAME]u8 = undefined;
    const home = env.homeDir(base[0 .. PATH_FRAME - SEG_PROJ.len - 1]);
    if (!home.found) return .{ .err = true }; // .err
    var base_len = home.len;
    @memcpy(base[base_len..][0..SEG_PROJ.len], SEG_PROJ);
    base_len += SEG_PROJ.len;
    base[base_len] = 0; // NUL for sys.open

    // --- open the directory ---
    const dir_raw = sys.open(@ptrCast(&base), .{ .ACCMODE = .RDONLY }, 0);
    if (dir_raw < 0) return .{ .err = true }; // .err
    const dir_fd: sys.fd_t = @intCast(dir_raw);
    defer _ = sys.close(dir_fd);

    var dentbuf: [DENTBUF_BYTES]u8 align(8) = undefined;
    while (true) {
        const got = sys.getdents64(dir_fd, &dentbuf, DENTBUF_BYTES);
        if (got <= 0) return .{ .err = true }; // 0 = end, <0 = error (.err_close)
        const size: usize = @intCast(got);

        var cur: usize = 0;
        while (cur < size) {
            const rec = dentbuf[cur..];
            const reclen = std.mem.readInt(u16, rec[DENT_RECLEN_OFF..][0..2], .little);
            cur += reclen;

            // d_name is NUL-terminated within the record.
            const name_ptr = rec[DENT_NAME_OFF..];
            var name_len: usize = 0;
            while (name_ptr[name_len] != 0) name_len += 1;
            const name = name_ptr[0..name_len];

            // skip "." and ".." (jsonl_locate.inc:83-92).
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;

            // Build candidate: base + name + "/" + uuid + ".jsonl" + NUL.
            var pos: usize = 0;
            @memcpy(out[pos..][0..base_len], base[0..base_len]);
            pos += base_len;
            @memcpy(out[pos..][0..name_len], name);
            pos += name_len;
            out[pos] = '/';
            pos += 1;
            @memcpy(out[pos..][0..uuid.len], uuid);
            pos += uuid.len;
            @memcpy(out[pos..][0..SEG_JSONL.len], SEG_JSONL);
            pos += SEG_JSONL.len;
            out[pos] = 0; // NUL just past the end

            // probe via open.
            const fd = sys.open(@ptrCast(out.ptr), .{ .ACCMODE = .RDONLY }, 0);
            if (fd < 0) continue; // .next_entry
            _ = sys.close(@intCast(fd));
            return .{ .len = pos };
        }
    }
}

// ── tests ─────────────────────────────────────────────────────────────────

const linux = std.os.linux;

test "jsonl_locate.find" {
    // Port of tests/test_find_jsonl.asm. Create the fixture
    //   $HOME/.claude/projects/-fastrecon-test-find-jsonl/<SID>.jsonl
    // then locate it by SID and verify the returned path ends with the
    // expected "/<SID>.jsonl".
    const test_sid = "00000000-aaaa-bbbb-cccc-fastrecontest";
    const seg_dir = "/.claude/projects/-fastrecon-test-find-jsonl";

    var dir_buf: [512]u8 = undefined;
    const home = env.homeDir(dir_buf[0 .. 512 - seg_dir.len - 1]);
    try std.testing.expect(home.found);
    var dlen = home.len;
    @memcpy(dir_buf[dlen..][0..seg_dir.len], seg_dir);
    dlen += seg_dir.len;
    dir_buf[dlen] = 0;

    // mkdir(dir, 0755) — ignore EEXIST.
    _ = linux.syscall2(.mkdir, @intFromPtr(&dir_buf), 0o755);

    // Build dir/<SID>.jsonl.
    var file_buf: [1024]u8 = undefined;
    @memcpy(file_buf[0..dlen], dir_buf[0..dlen]);
    var flen = dlen;
    file_buf[flen] = '/';
    flen += 1;
    @memcpy(file_buf[flen..][0..test_sid.len], test_sid);
    flen += test_sid.len;
    @memcpy(file_buf[flen..][0..SEG_JSONL.len], SEG_JSONL);
    flen += SEG_JSONL.len;
    file_buf[flen] = 0;

    // Create empty file.
    const cfd = sys.open(@ptrCast(&file_buf), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try std.testing.expect(cfd >= 0);
    _ = sys.close(@intCast(cfd));
    defer {
        _ = linux.syscall1(.unlink, @intFromPtr(&file_buf));
        _ = linux.syscall1(.rmdir, @intFromPtr(&dir_buf));
    }

    // --- locate ---
    var out: [1024]u8 = undefined;
    const r = findJsonlPath(test_sid, &out);
    try std.testing.expect(!r.err);
    try std.testing.expect(r.len > 0);
    try std.testing.expect(r.len < 1024);

    // Path must end with "<SID>.jsonl".
    const suffix = test_sid ++ SEG_JSONL;
    try std.testing.expect(r.len >= suffix.len);
    try std.testing.expectEqualStrings(suffix, out[r.len - suffix.len .. r.len]);
}
