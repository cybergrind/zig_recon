//! sessions.zig — read ~/.claude/sessions/{pid}.json and related helpers
//! (PLAN.md §3.2 step 8, §3.8).
//!
//! Port target: the FASM oracle `src/app/sessions.inc`
//! (`extract_session_id` / `build_session_path` / `pid_session_id`). The
//! sessions file is a small JSON object; we locate the top-level "sessionId"
//! string, build the on-disk path from $HOME and the pid, and map the file to
//! extract the UUID.
//!
//! Layer-3: depends on core/json.zig (findKey), core/str.zig (memcpy),
//! core/num.zig (formatU64), os/env.zig (homeDir) and os/io.zig
//! (readFileAll / releaseFile).

const std = @import("std");
const json = @import("../core/json.zig");
const str = @import("../core/str.zig");
const num = @import("../core/num.zig");
const env = @import("../os/env.zig");
const io = @import("../os/io.zig");

/// Top-level JSON key naming the session UUID (sessions.inc `_skey_session_id`).
const KEY_SESSION_ID = "sessionId";
/// Path segment appended after $HOME (sessions.inc `_seg_dot_claude`).
const SEG_DOT_CLAUDE = "/.claude/sessions/";
/// File extension appended after the pid (sessions.inc `_seg_json_ext`).
const SEG_JSON_EXT = ".json";

/// extractSessionId (sessions.inc:7-46) — locate the top-level "sessionId"
/// string in the JSON object `buf` and copy its inner text (no quotes) into
/// `out`, returning the copied length. Returns null on a miss (oracle rcx = -1):
/// key absent, or the value is not a `"…"` string.
///
/// `out` must be large enough to hold the value (a UUID is 36 bytes); the copy
/// is bounded by `out.len`.
pub fn extractSessionId(buf: []const u8, out: []u8) ?usize {
    // findKey scans the depth-1 object that begins at buf[0]; the oracle calls
    // json_find_key with the whole buffer and relies on a leading '{'.
    const p = json.skipWs(buf, 0);
    const value = json.findKey(buf, p, KEY_SESSION_ID) orelse return null;

    // Value must be a quoted string; strip the surrounding quotes.
    if (value.len < 2 or value[0] != '"') return null;
    const inner = value[1 .. value.len - 1];

    const n = @min(inner.len, out.len);
    _ = str.memcpy(out[0..n], inner[0..n]);
    return n;
}

/// buildSessionPath (sessions.inc:52-106) — write
/// "${HOME}/.claude/sessions/{pid}.json" into `out`, NUL-terminated, and return
/// the path length (excluding the NUL). Returns null when $HOME is unavailable
/// (oracle rcx = -1). `out` must be >= 256 bytes for safety (the oracle's
/// contract); the NUL is written at `out[len]`.
pub fn buildSessionPath(pid: u64, out: []u8) ?usize {
    const home = env.homeDir(out);
    if (!home.found) return null;
    var cursor = home.len;

    _ = str.memcpy(out[cursor..], SEG_DOT_CLAUDE);
    cursor += SEG_DOT_CLAUDE.len;

    cursor += num.formatU64(out[cursor..], pid);

    _ = str.memcpy(out[cursor..], SEG_JSON_EXT);
    cursor += SEG_JSON_EXT.len;

    out[cursor] = 0; // NUL terminate
    return cursor;
}

/// pidSessionId (sessions.inc:111-167) — resolve
/// "${HOME}/.claude/sessions/{pid}.json", map it, and extract the "sessionId"
/// UUID into `out`. The mapping is released before returning. Returns the UUID
/// length, or null (oracle rcx = -1) when the path can't be built, the file is
/// missing/empty, or no "sessionId" is present.
pub fn pidSessionId(pid: u64, out: []u8) ?usize {
    var path_buf: [512]u8 = undefined;
    const path_len = buildSessionPath(pid, &path_buf) orelse return null;
    const path: [*:0]const u8 = @ptrCast(&path_buf);
    _ = path_len;

    const f = io.readFileAll(path);
    // Open failure (oracle .out_open_fail) or empty file (rax == 0 → treated as
    // a failure here: an empty sessions file has no "sessionId").
    if (f.failed() or f.len == 0) {
        io.releaseFile(f.ptr, f.len);
        return null;
    }

    const result = extractSessionId(f.bytes(), out);
    io.releaseFile(f.ptr, f.len);
    return result;
}

// ── tests ────────────────────────────────────────────────────────────────────

const sys = @import("../os/sys.zig");
const linux = std.os.linux;

test "sessions.extract_id" {
    // Port of tests/test_extract_session_id.asm.
    var outbuf: [64]u8 = undefined;

    // ok case: top-level "sessionId" → 36-byte UUID.
    const doc1 =
        "{\"pid\":102861,\"sessionId\":\"4efdb386-fa87-4e0e-aa83-5bff2f6f5e6a\",\"cwd\":\"/x\"}";
    const exp1 = "4efdb386-fa87-4e0e-aa83-5bff2f6f5e6a";
    const n = extractSessionId(doc1, &outbuf) orelse return error.Unexpected;
    try std.testing.expectEqual(@as(usize, 36), n);
    try std.testing.expectEqualStrings(exp1, outbuf[0..n]);

    // missing key → null (oracle rcx = -1).
    const doc2 = "{\"pid\":1,\"foo\":\"bar\"}";
    try std.testing.expectEqual(@as(?usize, null), extractSessionId(doc2, &outbuf));
}

test "sessions.pid_session" {
    // Port of tests/test_pid_session.asm: write a fixture sessions file at the
    // path buildSessionPath computes, extract its UUID end-to-end, then verify
    // the not-found case after deleting the fixture.
    const TEST_PID: u64 = 4242000000; // almost certainly free

    var path_buf: [512]u8 = undefined;
    const path_len = buildSessionPath(TEST_PID, &path_buf) orelse return error.NoHome;
    try std.testing.expect(path_len > 0);
    const path: [*:0]const u8 = @ptrCast(&path_buf);

    // Create the fixture file with known content.
    const fixture =
        "{\"pid\":4242000000,\"sessionId\":\"abcdef01-2345-6789-abcd-ef0123456789\",\"cwd\":\"/x\",\"startedAt\":1}";
    const expected_uuid = "abcdef01-2345-6789-abcd-ef0123456789";

    const fd_raw = sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try std.testing.expect(fd_raw >= 0);
    const fd: sys.fd_t = @intCast(fd_raw);
    const w = sys.write(fd, fixture.ptr, fixture.len);
    try std.testing.expectEqual(@as(isize, @intCast(fixture.len)), w);
    _ = sys.close(fd);

    // pidSessionId → 36-byte UUID matching the fixture.
    var uuid_buf: [64]u8 = undefined;
    const got = pidSessionId(TEST_PID, &uuid_buf) orelse return error.Missed;
    try std.testing.expectEqual(@as(usize, 36), got);
    try std.testing.expectEqualStrings(expected_uuid, uuid_buf[0..got]);

    // Cleanup: unlink the fixture.
    _ = linux.syscall1(.unlink, @intFromPtr(path));

    // not-found case: same pid, file now gone → null (oracle rcx = -1).
    try std.testing.expectEqual(@as(?usize, null), pidSessionId(TEST_PID, &uuid_buf));
}
