//! json.zig — minimal JSON scanning primitives (PLAN.md §2.2 LAYER 1).
//!
//! Port target: the FASM oracle `src/core/json.inc` (skipWs / skipString /
//! skipValue / findKey). This is a non-allocating, single-pass scanner over a
//! byte buffer — never a full parse tree — matching the oracle's contract.
//! Designed for the well-formed JSONL records Claude Code emits; not a
//! validator. On malformed input the scan stops at end-of-buffer and the caller
//! sees an unmatched range, exactly as the oracle does.
//!
//! The oracle works on a half-open [p, end) pointer range and returns the new
//! `p`. Idiomatic Zig equivalent: operate on `buf: []const u8` with a `usize`
//! start index and return the new index (a position in `[start, buf.len]`).
//! `findKey` returns the matched value as a sub-slice of `buf` (or null on a
//! miss) instead of the oracle's (value_start, value_end) pointer pair.
//!
//! Layer-1: depends only on LAYER-0 `core/str.zig` (and std for testing).

const std = @import("std");
const str = @import("str.zig");

/// skipWs — advance past ASCII whitespace (space, tab, LF, CR) starting at
/// `p`, returning the index of the first non-whitespace byte or `buf.len`
/// (json.inc:12-31). `p` must be in `[0, buf.len]`.
pub fn skipWs(buf: []const u8, p: usize) usize {
    var i = p;
    while (i < buf.len) : (i += 1) {
        switch (buf[i]) {
            ' ', '\t', '\n', '\r' => {},
            else => return i,
        }
    }
    return i;
}

/// skipString — given `buf[p] == '"'`, return the index one past the closing
/// quote, or `buf.len` if unterminated (json.inc:35-57). A backslash escapes
/// the following byte unconditionally. If `p >= buf.len` the index is returned
/// unchanged.
pub fn skipString(buf: []const u8, p: usize) usize {
    if (p >= buf.len) return p;
    var i = p + 1; // skip opening quote
    while (i < buf.len) {
        switch (buf[i]) {
            '"' => return i + 1, // one past closing quote
            '\\' => i += 2, // escape: skip backslash + next byte
            else => i += 1,
        }
    }
    return i;
}

/// skipValue — skip exactly one JSON value starting at `p`, returning the index
/// one past it (json.inc:63-154). Strings delegate to `skipString`;
/// objects/arrays are brace/bracket-balanced while ignoring braces inside
/// strings; numbers and literals consume the continuation set
/// `[0-9A-Za-z-+._]`.
pub fn skipValue(buf: []const u8, p: usize) usize {
    if (p >= buf.len) return p;
    switch (buf[p]) {
        '"' => return skipString(buf, p),
        '{', '[' => {
            // Brace/bracket-balanced skip; strings are skipped wholesale so
            // braces inside them never affect the depth.
            var i = p;
            var depth: usize = 0;
            while (i < buf.len) {
                switch (buf[i]) {
                    '"' => {
                        i = skipString(buf, i);
                    },
                    '{', '[' => {
                        depth += 1;
                        i += 1;
                    },
                    '}', ']' => {
                        depth -= 1;
                        i += 1;
                        if (depth == 0) return i;
                    },
                    else => i += 1,
                }
            }
            return i;
        },
        else => {
            // literal / number: consume the continuation set.
            var i = p;
            while (i < buf.len) : (i += 1) {
                switch (buf[i]) {
                    '0'...'9', 'A'...'Z', 'a'...'z', '-', '+', '.', '_' => {},
                    else => return i,
                }
            }
            return i;
        },
    }
}

/// findKey — locate a depth-1 key in the object that begins at `buf[p] == '{'`
/// and return its value as a sub-slice of `buf`, or null on a miss
/// (json.inc:162-279). Whitespace around the `:` separator is tolerated. The
/// returned slice spans the raw value text (post-colon, ws-skipped, through
/// one-past-end of the value) — for a string value it includes the surrounding
/// quotes, mirroring the oracle's (value_start, value_end) range.
pub fn findKey(buf: []const u8, p: usize, key: []const u8) ?[]const u8 {
    if (p >= buf.len or buf[p] != '{') return null;
    var i = p + 1; // past '{'
    while (true) {
        i = skipWs(buf, i);
        if (i >= buf.len) return null;
        if (buf[i] == '}') return null; // empty / exhausted
        if (buf[i] != '"') return null; // malformed

        const quote = i;
        i = skipString(buf, i); // one past closing quote
        // key span is [quote+1 .. i-1)
        const key_start = quote + 1;
        const key_end = i - 1; // drop trailing quote

        const matched = (key_end - key_start) == key.len and
            str.memcmp(buf[key_start..key_end], key) == 0;

        // Skip ws + ':' + ws to reach the value.
        i = skipWs(buf, i);
        if (i >= buf.len or buf[i] != ':') return null;
        i += 1;
        i = skipWs(buf, i);

        const value_start = i;
        i = skipValue(buf, i);
        const value_end = i;

        if (matched) return buf[value_start..value_end];

        // Not this key: expect ',' (continue) or '}' (miss).
        i = skipWs(buf, i);
        if (i >= buf.len) return null;
        switch (buf[i]) {
            ',' => i += 1,
            else => return null, // '}' or anything else ends the search
        }
    }
}

// ── tests ────────────────────────────────────────────────────────────────────

test "json.skip" {
    // Port of tests/test_json_skip.asm. Pointer offsets become slice indices.
    const expectEqual = std.testing.expectEqual;

    // ws: "   x" -> first non-ws at index 3.
    try expectEqual(@as(usize, 3), skipWs("   x", 0));
    // ws empty: p == end stays.
    try expectEqual(@as(usize, 0), skipWs("   x"[0..0], 0));

    // string: "abc" (5 bytes) -> one past closing quote = 5.
    try expectEqual(@as(usize, 5), skipString("\"abc\"", 0));
    // string with escape: "a\"b" (6 bytes) -> 6.
    try expectEqual(@as(usize, 6), skipString("\"a\\\"b\"", 0));

    // value: number 12345 followed by comma -> stops at the comma (index 5).
    try expectEqual(@as(usize, 5), skipValue("12345,", 0));
    // value: nested object {"a":{"b":1}} (13 bytes) -> 13.
    try expectEqual(@as(usize, 13), skipValue("{\"a\":{\"b\":1}}", 0));
    // value: string with brace inside "a{b" (5 bytes) -> 5 (brace ignored).
    try expectEqual(@as(usize, 5), skipValue("\"a{b\"", 0));
    // value: literal true (4 bytes) -> 4.
    try expectEqual(@as(usize, 4), skipValue("true", 0));
}

test "json.find_key" {
    // Port of tests/test_json_find_key.asm. The oracle's (value_start,
    // value_end) pointer pair becomes the returned sub-slice; we assert the
    // slice contents (which encode both the offsets and the length).
    const expectEqualStrings = std.testing.expectEqualStrings;
    const expectEqual = std.testing.expectEqual;

    const doc1 = "{\"type\":\"msg\",\"n\":42}"; // 21 bytes
    // "type" -> value range [8,13) = the quoted "msg".
    try expectEqualStrings("\"msg\"", findKey(doc1, 0, "type").?);
    // "n" -> value range [18,20) = "42".
    try expectEqualStrings("42", findKey(doc1, 0, "n").?);
    // missing key -> null (oracle rcx = -1).
    try expectEqual(@as(?[]const u8, null), findKey(doc1, 0, "nothere"));

    const doc2 = "{\"outer\":{\"x\":1,\"y\":2}}"; // 23 bytes
    // top-level "outer" -> value = whole inner object [9,22).
    try expectEqualStrings("{\"x\":1,\"y\":2}", findKey(doc2, 0, "outer").?);
    // searching the inner object slice for "x" -> hit (value "1").
    const inner = doc2[9..22];
    try std.testing.expect(findKey(inner, 0, "x") != null);
    try expectEqualStrings("1", findKey(inner, 0, "x").?);

    const doc3 = "{\"a\" : 7}"; // ws around colon
    // "a" -> value range [7,8) = "7".
    try expectEqualStrings("7", findKey(doc3, 0, "a").?);
}
