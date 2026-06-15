//! jsonl_parse.zig — extract model / tokens / timestamp from a JSONL buffer
//! (PLAN.md §3.3; port of the FASM oracle `src/app/jsonl_parse.inc`).
//!
//! Scans a transcript buffer line by line and folds each qualifying record into
//! a 128-byte `Info` (layout.INFO_* — jsonl_parse.inc:14-20):
//!
//!   - assistant lines (without "<synthetic>"): update timestamp, message.model,
//!     and message.usage tokens. input = input_tokens + cache_creation_input_tokens
//!     + cache_read_input_tokens; output = output_tokens.
//!   - user / system lines: update ONLY the timestamp (last-activity advances
//!     even mid-generation, before the reply assistant line is written).
//!
//! The LAST matching line wins for each field it updates. Keys are verbatim
//! from _data.inc:62-87.
//!
//! Layer: depends on layout.zig (INFO_* sizes), core/json.zig (findKey) and
//! core/num.zig (parseU64).

const std = @import("std");
const layout = @import("../layout.zig");
const json = @import("../core/json.zig");
const num = @import("../core/num.zig");

/// Maximum bytes stored for the model id (jsonl_parse.inc:8, INFO model_buf).
const MODEL_CAP: usize = 64;
/// Maximum bytes stored for the timestamp string (inc:9, INFO ts_buf).
const TS_CAP: usize = 32;

/// jsonl_info — the parsed per-transcript summary (layout.INFO_*,
/// jsonl_parse.inc:3-9). `model_len` / `ts_len` are the populated prefix lengths
/// of the respective fixed buffers (0 ⇒ absent). `input` is the SUM of
/// input_tokens + cache_creation_input_tokens + cache_read_input_tokens.
pub const Info = struct {
    model_len: u64 = 0,
    input: u64 = 0,
    output: u64 = 0,
    ts_len: u64 = 0,
    model_buf: [MODEL_CAP]u8 = [_]u8{0} ** MODEL_CAP,
    ts_buf: [TS_CAP]u8 = [_]u8{0} ** TS_CAP,

    comptime {
        // Pin the field offsets/sizes against the frozen layout contract.
        std.debug.assert(@offsetOf(Info, "model_len") == layout.INFO_OFF_MODEL_LEN);
        std.debug.assert(@offsetOf(Info, "input") == layout.INFO_OFF_INPUT);
        std.debug.assert(@offsetOf(Info, "output") == layout.INFO_OFF_OUTPUT);
        std.debug.assert(@offsetOf(Info, "ts_len") == layout.INFO_OFF_TS_LEN);
        std.debug.assert(@offsetOf(Info, "model_buf") == layout.INFO_OFF_MODEL_BUF);
        std.debug.assert(@offsetOf(Info, "ts_buf") == layout.INFO_OFF_TS_BUF);
        std.debug.assert(@sizeOf(Info) == layout.INFO_BYTES);
    }
};

/// If `val` is a quoted string, return its inner content (between the quotes);
/// otherwise null. Mirrors the oracle's `[rax]=='"'` / inc rax / dec rdx /
/// `cmp rax,rdx; ja skip` guard, which also rejects an empty-or-inverted range.
fn innerString(val: []const u8) ?[]const u8 {
    if (val.len < 2 or val[0] != '"' or val[val.len - 1] != '"') return null;
    return val[1 .. val.len - 1];
}

/// Copy up to `dst.len` bytes of `src` into `dst`, returning the count copied.
fn copyTrunc(dst: []u8, src: []const u8) usize {
    const n = @min(src.len, dst.len);
    @memcpy(dst[0..n], src[0..n]);
    return n;
}

/// Sum the unsigned decimal value of a depth-1 key in `usage` (a "{...}" slice),
/// adding it to `acc`. A missing key leaves `acc` unchanged (jsonl_parse.inc
/// .no_inp/.no_cc/.no_cr). The value slice is fed to parseU64, which stops at
/// the first non-digit (the trailing ',' or '}').
fn addUsage(usage: []const u8, key: []const u8, acc: u64) u64 {
    if (json.findKey(usage, 0, key)) |val| {
        return acc +% num.parseU64(val).value;
    }
    return acc;
}

/// parseJsonlBuf(buf, info) — fold every qualifying JSONL line in `buf` into
/// `*info` (jsonl_parse.inc:67). The caller owns `info` (zero it first if a
/// fresh summary is wanted). Always succeeds (the oracle returns rax = 0).
pub fn parseJsonlBuf(buf: []const u8, info: *Info) void {
    var i: usize = 0;
    while (i < buf.len) {
        // line span = [line_start, line_end), '\n' excluded.
        const line_start = i;
        var line_end = i;
        while (line_end < buf.len and buf[line_end] != '\n') line_end += 1;
        i = if (line_end < buf.len) line_end + 1 else line_end;
        const line = buf[line_start..line_end];

        // -- top-level "type" --
        const type_val = json.findKey(line, 0, "type") orelse continue;
        const type_str = innerString(type_val) orelse continue;

        if (std.mem.eql(u8, type_str, "assistant")) {
            parseAssistant(line, info);
        } else if (std.mem.eql(u8, type_str, "user") or std.mem.eql(u8, type_str, "system")) {
            // timestamp-only update (jsonl_parse.inc:155-183).
            updateTimestamp(line, info);
        }
        // any other type: ignore the line.
    }
}

/// Extract the top-level "timestamp" of `line` into `info.ts_buf`, truncated to
/// TS_CAP. No-op if the key is absent or not a (non-empty) quoted string.
fn updateTimestamp(line: []const u8, info: *Info) void {
    const ts_val = json.findKey(line, 0, "timestamp") orelse return;
    const ts = innerString(ts_val) orelse return;
    if (ts.len == 0) return; // oracle: cmp rax,rdx; ja -> skip
    info.ts_len = copyTrunc(&info.ts_buf, ts);
}

/// Full assistant-line extraction (jsonl_parse.inc:185-338): skip "<synthetic>"
/// lines, then update timestamp, message.model and message.usage tokens.
fn parseAssistant(line: []const u8, info: *Info) void {
    // -- skip if the line contains "<synthetic>" (inc:187-195) --
    if (std.mem.indexOf(u8, line, "<synthetic>") != null) return;

    // -- top-level "timestamp" (inc:197-224) --
    updateTimestamp(line, info);

    // -- top-level "message" object (inc:226-238) --
    const msg = json.findKey(line, 0, "message") orelse return;
    if (msg.len == 0 or msg[0] != '{') return;

    // -- message.model (inc:240-266) --
    if (json.findKey(msg, 0, "model")) |model_val| {
        if (innerString(model_val)) |model| {
            if (model.len > 0) info.model_len = copyTrunc(&info.model_buf, model);
        }
    }

    // -- message.usage object (inc:269-280) --
    const usage = json.findKey(msg, 0, "usage") orelse return;
    if (usage.len == 0 or usage[0] != '{') return;

    // input = input_tokens + cache_creation_input_tokens + cache_read_input_tokens.
    var input: u64 = 0;
    input = addUsage(usage, "input_tokens", input);
    input = addUsage(usage, "cache_creation_input_tokens", input);
    input = addUsage(usage, "cache_read_input_tokens", input);
    info.input = input;

    // output = output_tokens (inc:327-338).
    if (json.findKey(usage, 0, "output_tokens")) |out_val| {
        info.output = num.parseU64(out_val).value;
    }
}

// ── tests ─────────────────────────────────────────────────────────────────

test "jsonl_parse.parse" {
    // Port of tests/test_parse_jsonl.asm.
    const doc =
        "{\"type\":\"user\",\"timestamp\":\"2025-01-01T00:00:00.000Z\",\"message\":{\"role\":\"user\"}}\n" ++
        "{\"type\":\"assistant\",\"timestamp\":\"2025-06-01T12:00:00.000Z\",\"message\":{\"model\":\"claude-opus-4-7\",\"usage\":{\"input_tokens\":50,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0,\"output_tokens\":10}}}\n" ++
        "{\"type\":\"assistant\",\"message\":{\"model\":\"<synthetic>\",\"usage\":{\"input_tokens\":99999,\"output_tokens\":99999}}}\n" ++
        "{\"type\":\"assistant\",\"timestamp\":\"2025-12-31T23:59:59.000Z\",\"message\":{\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":1000,\"cache_creation_input_tokens\":200,\"cache_read_input_tokens\":300,\"output_tokens\":42}}}\n";

    var info = Info{};
    parseJsonlBuf(doc, &info);

    // latest assistant model = "claude-sonnet-4-6" (17 bytes)
    try std.testing.expectEqual(@as(u64, 17), info.model_len);
    try std.testing.expectEqualStrings("claude-sonnet-4-6", info.model_buf[0..info.model_len]);

    // tokens: input = 1000+200+300 = 1500, output = 42
    try std.testing.expectEqual(@as(u64, 1500), info.input);
    try std.testing.expectEqual(@as(u64, 42), info.output);

    // latest timestamp = "2025-12-31T23:59:59.000Z" (24 chars)
    try std.testing.expectEqual(@as(u64, 24), info.ts_len);
    try std.testing.expectEqualStrings("2025-12-31T23:59:59.000Z", info.ts_buf[0..info.ts_len]);
}

test "jsonl_parse.activity" {
    // Port of tests/test_parse_jsonl_activity.asm: the trailing user line wins
    // for last-activity timestamp, while model/tokens stay from the last
    // assistant line.
    const doc =
        "{\"type\":\"assistant\",\"timestamp\":\"2026-05-09T10:00:00.000Z\",\"message\":{\"model\":\"claude-opus-4-7\",\"usage\":{\"input_tokens\":1000,\"cache_creation_input_tokens\":200,\"cache_read_input_tokens\":300,\"output_tokens\":42}}}\n" ++
        "{\"type\":\"user\",\"timestamp\":\"2026-05-09T11:30:00.000Z\",\"message\":{\"role\":\"user\",\"content\":\"more please\"}}\n";

    var info = Info{};
    parseJsonlBuf(doc, &info);

    // model + tokens from the last assistant line.
    try std.testing.expectEqual(@as(u64, 15), info.model_len);
    try std.testing.expectEqualStrings("claude-opus-4-7", info.model_buf[0..info.model_len]);
    try std.testing.expectEqual(@as(u64, 1500), info.input);
    try std.testing.expectEqual(@as(u64, 42), info.output);

    // last activity = the trailing user timestamp.
    try std.testing.expectEqual(@as(u64, 24), info.ts_len);
    try std.testing.expectEqualStrings("2026-05-09T11:30:00.000Z", info.ts_buf[0..info.ts_len]);
}
