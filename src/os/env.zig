//! env.zig — environment-variable lookup via /proc/self/environ
//! (PLAN.md §3.7, LAYER 2).
//!
//! Port target: the FASM oracle `src/os/env.inc` (`_env_load` / `read_env_var`
//! / `home_dir`). The contents of /proc/self/environ are NUL-separated
//! "name=value" entries. We slurp the whole thing once into a buffer, then scan
//! on each call.
//!
//! Built on the LAYER-0 `os/sys.zig` raw-syscall wrappers. The sys layer has no
//! error sets: callers test the sign of the raw `isize`.

const std = @import("std");
const sys = @import("sys.zig");

/// /proc/self/environ slurp buffer capacity (env.inc:6).
const ENV_BUF_CAP: usize = 8192;

/// Process-wide environment cache. Lazily loaded on first lookup, mirroring the
/// oracle's `_env_loaded` / `_env_buf` / `_env_len` statics (env.inc:9). The
/// FASM build keeps these in the arena; here a module-level `var` plays the same
/// role (single-threaded binary, `build.zig` sets `single_threaded = true`).
var env_buf: [ENV_BUF_CAP]u8 = undefined;
var env_len: usize = 0;
var env_loaded: bool = false;

/// _env_load — read /proc/self/environ into `env_buf` exactly once. Returns 0
/// on success or the negative -errno from open (env.inc:11). Idempotent.
fn envLoad() isize {
    if (env_loaded) return 0;

    const fd = sys.open("/proc/self/environ", .{ .ACCMODE = .RDONLY }, 0);
    if (fd < 0) return fd;

    var total: usize = 0;
    while (total < ENV_BUF_CAP) {
        const rc = sys.read(@intCast(fd), env_buf[total..].ptr, ENV_BUF_CAP - total);
        if (rc <= 0) break;
        total += @intCast(rc);
    }
    _ = sys.close(@intCast(fd));

    env_len = total;
    env_loaded = true;
    return 0;
}

/// Result of `readEnvVar`: `len` = bytes of the value copied into the caller's
/// buffer (possibly truncated to the buffer size); `found` is false when the
/// variable is absent or the environ slurp failed (env.inc:53, r8 = 0/-1).
pub const EnvResult = struct {
    len: usize = 0,
    found: bool = false,
};

/// readEnvVar — look up `name` in /proc/self/environ and copy its value into
/// `out`, truncating to `out.len` if necessary (env.inc:54). Returns the copied
/// length and a found flag. The match requires an exact "name=" prefix on an
/// entry.
pub fn readEnvVar(name: []const u8, out: []u8) EnvResult {
    if (envLoad() < 0) return .{ .found = false };

    const data = env_buf[0..env_len];
    var i: usize = 0;
    while (i < data.len) {
        // entry = data[i .. next NUL)
        var end = i;
        while (end < data.len and data[end] != 0) end += 1;
        const entry = data[i..end];

        // match "name=" : entry must be longer than name and have '=' at name.len
        if (entry.len > name.len and
            std.mem.eql(u8, entry[0..name.len], name) and
            entry[name.len] == '=')
        {
            const value = entry[name.len + 1 ..];
            const copy_len = @min(value.len, out.len);
            @memcpy(out[0..copy_len], value[0..copy_len]);
            return .{ .len = copy_len, .found = true };
        }

        // advance past this entry's NUL terminator
        i = if (end < data.len) end + 1 else end;
        if (end >= data.len) break;
    }
    return .{ .found = false };
}

/// homeDir — copy $HOME into `out` (env.inc:146). Thin wrapper over
/// `readEnvVar("HOME", …)`.
pub fn homeDir(out: []u8) EnvResult {
    return readEnvVar("HOME", out);
}

// ── tests ────────────────────────────────────────────────────────────────────

test "env.scan" {
    // Port of tests/test_env.asm: HOME must be present and absolute; a bogus
    // variable name must report not-found.
    var outbuf: [256]u8 = undefined;

    const home = homeDir(&outbuf);
    try std.testing.expect(home.found);
    try std.testing.expect(home.len > 0);
    try std.testing.expectEqual(@as(u8, '/'), outbuf[0]);

    const bogus = readEnvVar("FAST_RECON_NEVER_SET_VAR_77", &outbuf);
    try std.testing.expect(!bogus.found);
}
