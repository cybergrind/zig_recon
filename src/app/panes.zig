//! panes.zig — parse `tmux list-panes -a -F` output (PLAN.md §2.2 LAYER 2).
//!
//! Port of the FASM oracle `src/app/panes.inc` (parse_claude_panes,
//! _split_field_pipe). The tmux format string is
//!   "#{pane_id}|#{session_name}|#{pane_pid}|#{pane_current_command}"
//! so each line splits on '|' into exactly four fields. Only rows whose 4th
//! field is exactly the 6 bytes "claude" are kept; the slices in each output
//! record point INTO `buf` (zero-copy — caller must keep `buf` alive).
//!
//! Layer-2: depends on layout.zig + core/num.zig.

const std = @import("std");
const layout = @import("../layout.zig");
const num = @import("../core/num.zig");

/// One parsed claude pane (the in-memory view of a PANE_REC_BYTES record).
/// `name`/`cmd`/`pane_id` are sub-slices of the input buffer. `cmd` is always
/// the 6 bytes "claude" (only those rows are kept). `pid` is parsed from field
/// 3 via parseU64.
pub const Pane = struct {
    name: []const u8, // PANE_OFF_NAME_PTR / PANE_OFF_NAME_LEN
    pid: u64, // PANE_OFF_PID
    cmd: []const u8, // PANE_OFF_CMD_PTR / PANE_OFF_CMD_LEN (always "claude")
    pane_id: []const u8, // PANE_OFF_PANE_ID_PTR / PANE_OFF_PANE_ID_LEN
};

/// The exact command bytes kept (panes.inc:107 str_claude, :102 len==6 gate).
const CLAUDE = "claude";

/// _split_field_pipe — index (relative to `s`) of the first '|' in `s`, or
/// `s.len` if none (panes.inc:18-29).
fn splitFieldPipe(s: []const u8) usize {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '|') return i;
    }
    return i;
}

/// parseClaudePanes — split each newline-delimited line of `buf` into four
/// '|'-fields and append a Pane for every row whose 4th field is exactly
/// "claude". Writes at most `out.len` records (the oracle's out_cap gate,
/// panes.inc:50-51) and returns the count written (panes.inc:31).
///
/// A line missing any of the first three '|' separators is skipped (the oracle
/// `cmp rax,rbx / jae .next_line` on each split, :67,:80,:91). A trailing line
/// with no newline is still parsed (the EOL scan stops at buf_end). pid is
/// parsed leniently with parseU64 (a non-numeric field yields 0, matching the
/// oracle's parse_u64).
pub fn parseClaudePanes(buf: []const u8, out: []Pane) usize {
    var n: usize = 0;
    var pos: usize = 0;
    while (pos < buf.len and n < out.len) {
        // line = [line_start, eol) (panes.inc:53-61).
        const line_start = pos;
        var eol = pos;
        while (eol < buf.len and buf[eol] != '\n') : (eol += 1) {}
        const line = buf[line_start..eol];

        // Advance `pos` past this line's newline for the next iteration. The
        // oracle's .next_line bumps rbx past the '\n' (panes.inc:142-144).
        pos = if (eol < buf.len) eol + 1 else eol;

        // field 1: pane_id (panes.inc:63-75).
        var p = splitFieldPipe(line);
        if (p >= line.len) continue; // no '|' -> skip line (panes.inc:67-68).
        const pane_id = line[0..p];
        var rest = line[p + 1 ..];

        // field 2: session_name (panes.inc:77-86).
        p = splitFieldPipe(rest);
        if (p >= rest.len) continue; // panes.inc:80-81.
        const name = rest[0..p];
        rest = rest[p + 1 ..];

        // field 3: pid (panes.inc:88-97).
        p = splitFieldPipe(rest);
        if (p >= rest.len) continue; // panes.inc:91-92.
        const pid_field = rest[0..p];
        rest = rest[p + 1 ..];

        // field 4: cmd = remainder of line (panes.inc:99-112).
        const cmd = rest;
        if (cmd.len != CLAUDE.len) continue; // len==6 gate (panes.inc:102-103).
        if (!std.mem.eql(u8, cmd, CLAUDE)) continue; // memcmp (panes.inc:106-112).

        const pid = num.parseU64(pid_field).value; // panes.inc:115-121.

        out[n] = .{
            .name = name,
            .pid = pid,
            .cmd = cmd,
            .pane_id = pane_id,
        };
        n += 1;
    }
    return n;
}

// ── tests ────────────────────────────────────────────────────────────────────

test "panes.parse" {
    // Port of tests/test_parse_panes.asm.
    const expectEqual = std.testing.expectEqual;
    const expectEqualStrings = std.testing.expectEqualStrings;

    var recs: [8]Pane = undefined;

    const input =
        "%1|sess1|100|zsh\n" ++
        "%2|sess2|200|claude\n" ++
        "%3|foo|999|vim\n" ++
        "%4|bar|12345|claude\n";

    {
        const n = parseClaudePanes(input, &recs);
        try expectEqual(@as(usize, 2), n);

        // rec[0]: name "sess2" (len 5), pid 200.
        try expectEqual(@as(usize, 5), recs[0].name.len);
        try expectEqual(@as(u64, 200), recs[0].pid);
        try expectEqualStrings("sess2", recs[0].name);
        try expectEqualStrings("claude", recs[0].cmd);
        try expectEqualStrings("%2", recs[0].pane_id);

        // rec[1]: name "bar" (len 3), pid 12345.
        try expectEqual(@as(usize, 3), recs[1].name.len);
        try expectEqual(@as(u64, 12345), recs[1].pid);
        try expectEqualStrings("bar", recs[1].name);
    }

    // empty buffer -> 0.
    try expectEqual(@as(usize, 0), parseClaudePanes("", &recs));

    // no trailing newline still parses.
    {
        const n = parseClaudePanes("%5|only|7|claude", &recs);
        try expectEqual(@as(usize, 1), n);
        try expectEqual(@as(u64, 7), recs[0].pid);
        try expectEqualStrings("only", recs[0].name);
    }

    // out_cap gate: cap of 1 over two claude lines yields only 1.
    {
        var one: [1]Pane = undefined;
        try expectEqual(@as(usize, 1), parseClaudePanes(input, &one));
    }

    // a line missing a '|' separator is skipped, not mis-parsed.
    {
        const n = parseClaudePanes("%6|broken-no-more-pipes\n%7|ok|9|claude\n", &recs);
        try expectEqual(@as(usize, 1), n);
        try expectEqual(@as(u64, 9), recs[0].pid);
    }
}

comptime {
    // Layer dependency: records mirror the FASM PANE_REC_BYTES layout.
    std.debug.assert(layout.PANE_REC_BYTES == 56);
}
