//! str.zig — byte-string primitives (PLAN.md §2.2 LAYER 0).
//!
//! Ports of the FASM oracle `src/core/str.inc` (memcpy / memset / memcmp /
//! strlen) plus the app-level `_strstr` (src/app/jsonl_parse.inc:353) and
//! `_basename` (src/app/git_info.inc:44). Idiomatic Zig: slices, not raw
//! pointer+length pairs, where the oracle's contract permits it.
//!
//! Layer-0: depends only on layout.zig (and std for testing).

const std = @import("std");
const layout = @import("../layout.zig");

/// memcpy — forward byte copy of `src` into `dst`, returning `dst`.
/// Mirrors the libc-style oracle (str.inc:13): caller guarantees the regions
/// do not overlap with `dst > src` by less than the length. The copy length is
/// `src.len`; `dst` must be at least that long.
pub fn memcpy(dst: []u8, src: []const u8) []u8 {
    std.debug.assert(dst.len >= src.len);
    var i: usize = 0;
    while (i < src.len) : (i += 1) dst[i] = src[i];
    return dst;
}

/// memset — store `byte` into every byte of `dst`, returning `dst`
/// (str.inc:20). A zero-length slice is a no-op.
pub fn memset(dst: []u8, byte: u8) []u8 {
    var i: usize = 0;
    while (i < dst.len) : (i += 1) dst[i] = byte;
    return dst;
}

/// memcmp — signed difference `a[i] - b[i]` at the first mismatching byte, or
/// 0 if the compared prefix matches (str.inc:30). The oracle takes an explicit
/// `len`; here we compare over the common prefix `n = min(a.len, b.len)`, so a
/// 0-length compare is equal. Callers that need exact-length semantics pass
/// equal-length slices, matching how the oracle's callers set `rdx`.
pub fn memcmp(a: []const u8, b: []const u8) i32 {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const diff = @as(i32, a[i]) - @as(i32, b[i]);
        if (diff != 0) return diff;
    }
    return 0;
}

/// strlen — count of bytes before the first NUL in a NUL-terminated buffer
/// (str.inc:48).
pub fn strlen(ptr: [*:0]const u8) usize {
    var n: usize = 0;
    while (ptr[n] != 0) : (n += 1) {}
    return n;
}

/// strstr — sub-slice of `hay` starting at the first occurrence of `needle`,
/// or null (jsonl_parse.inc:353). Semantics ported verbatim:
///   - empty needle           -> null (oracle treats needle_len==0 as a miss),
///   - needle longer than hay -> null,
///   - otherwise the leftmost match.
pub fn strstr(hay: []const u8, needle: []const u8) ?[]const u8 {
    if (needle.len == 0) return null;
    if (hay.len < needle.len) return null;
    const last_start = hay.len - needle.len; // inclusive upper bound
    var i: usize = 0;
    while (i <= last_start) : (i += 1) {
        if (memcmp(hay[i .. i + needle.len], needle) == 0) return hay[i..];
    }
    return null;
}

/// basename — sub-slice of `path` after the last '/', or the whole `path` if
/// it has no slash (git_info.inc:44). A trailing slash yields an empty slice
/// (the oracle's `.found` at rcx==len returns ptr+len with len 0).
pub fn basename(path: []const u8) []const u8 {
    var i: usize = path.len;
    while (i > 0) : (i -= 1) {
        if (path[i - 1] == '/') return path[i..];
    }
    return path;
}

// ── tests ────────────────────────────────────────────────────────────────────

test "str.memcmp" {
    // Port of tests/test_memcmp.asm. The oracle sign-normalizes results; we
    // assert the same sign relationships directly.
    const expectEqual = std.testing.expectEqual;

    // len 0 always equal (oracle rdx=0; here an empty common prefix).
    try expectEqual(@as(i32, 0), memcmp("hello"[0..0], "world"[0..0]));
    // equal 5 bytes
    try expectEqual(@as(i32, 0), memcmp("hello", "hello"));
    // "hello" vs "world" -> negative ('h' < 'w')
    try std.testing.expect(memcmp("hello", "world") < 0);
    // "world" vs "hello" -> positive
    try std.testing.expect(memcmp("world", "hello") > 0);
    // differ at byte 3: "abcDe" vs "abcZe" -> negative ('D' < 'Z')
    try std.testing.expect(memcmp("abcDe", "abcZe") < 0);

    // strstr / basename coverage (no separate gated name per the brief).
    try std.testing.expect(strstr("hello world", "world") != null);
    try expectEqual(@as(usize, 5), strstr("hello world", "world").?.len);
    try expectEqual(@as(?[]const u8, null), strstr("abc", "")); // empty needle
    try expectEqual(@as(?[]const u8, null), strstr("ab", "abc")); // too long
    try expectEqual(@as(?[]const u8, null), strstr("abc", "xyz")); // absent
    try expectEqual(@as(usize, 5), strstr("aXaXa", "aX").?.len); // leftmost

    try std.testing.expectEqualStrings("c", basename("/a/b/c"));
    try std.testing.expectEqualStrings("whole", basename("whole"));
    try std.testing.expectEqualStrings("", basename("a/b/")); // trailing slash
}

test "str.memops" {
    // Port of tests/test_memops.asm (memset + memcpy).
    const expectEqual = std.testing.expectEqual;

    // memset(buf, 0xAB, 8) with a sentinel byte at buf[8].
    var buf = [_]u8{0} ** 16;
    _ = memset(buf[0..8], 0xAB);
    try expectEqual(@as(u8, 0xAB), buf[0]);
    try expectEqual(@as(u8, 0xAB), buf[7]);
    try expectEqual(@as(u8, 0), buf[8]); // sentinel untouched

    // memset len=0 is a no-op.
    var buf2 = [_]u8{0} ** 4;
    _ = memset(buf2[0..0], 0xFF);
    try expectEqual(@as(u8, 0), buf2[0]);

    // memcpy("HELLO" -> buf3, 5) with sentinel at buf3[5].
    var buf3 = [_]u8{0} ** 8;
    _ = memcpy(buf3[0..5], "HELLO");
    try expectEqual(@as(u8, 'H'), buf3[0]);
    try expectEqual(@as(u8, 'O'), buf3[4]);
    try expectEqual(@as(u8, 0), buf3[5]); // sentinel intact

    // memcpy len=0.
    var buf4 = [_]u8{0} ** 4;
    _ = memcpy(buf4[0..0], "HELLO"[0..0]);
    try expectEqual(@as(u8, 0), buf4[0]);

    // memcpy/memset return their dst slice.
    try expectEqual(@as(usize, 5), memcpy(buf3[0..5], "HELLO").len);
}

test "str.strlen" {
    // Port of tests/test_strlen.asm.
    const expectEqual = std.testing.expectEqual;
    try expectEqual(@as(usize, 0), strlen("")); // empty -> 0
    try expectEqual(@as(usize, 1), strlen("a"));
    try expectEqual(@as(usize, 5), strlen("hello"));
    try expectEqual(@as(usize, 32), strlen("0123456789abcdef0123456789abcdef"));
}

comptime {
    // Make the layout.zig dependency real (Layer-0 contract: depend on layout
    // only).
    std.debug.assert(layout.MAX_PANES > 0);
}
