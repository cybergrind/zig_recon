//! status.zig — pane status classification (PLAN.md §3.6).
//!
//! Port of the FASM oracle `src/app/status.inc`. Classifies a Claude Code tmux
//! pane into one of:
//!   New     = 0  (zero tokens — caller decides; phantom in the live path)
//!   Working = 1  (a line whose first non-WS glyph is a spinner AND that line
//!                 contains the U+2026 ellipsis "…")
//!   Input   = 2  (last non-empty line contains "Esc to cancel", or any line
//!                 contains "❯ <digit>")
//!   Idle    = 3  (anything else)
//! Precedence: Working > Input > Idle (the "Esc to cancel" last-line check
//! forces Input regardless, status.inc:193-205).
//!
//! Layer-3: depends on layout.zig (status codes / CPS_OUT_BYTES), core/str.zig
//! (strstr), os/proc.zig (execCapture) and os/arena.zig (the CPS_OUT region).

const std = @import("std");
const layout = @import("../layout.zig");
const str = @import("../core/str.zig");
const proc = @import("../os/proc.zig");
const arena = @import("../os/arena.zig");

/// U+2026 "…" ellipsis, UTF-8 (status.inc `_psf_ellipsis`).
const ELLIPSIS = "\xE2\x80\xA6";
/// U+276F "❯" chevron, UTF-8 (status.inc `_psf_chevron`).
const CHEVRON = "\xE2\x9D\xAF";
/// "Esc to cancel" Input marker (status.inc `_psf_marker_esc`).
const MARKER_ESC = "Esc to cancel";

/// isSpinnerUtf8 (status.inc:22) — does the prefix at `bytes` decode to one of
/// the Claude Code activity glyphs?
///   U+2720..U+2767  (Dingbats spinners) → E2 9C A0..E2 9D A7
///   U+23FA          (record glyph ⏺)    → E2 8F BA
///   U+00B7          (middle dot ·)       → C2 B7
pub fn isSpinnerUtf8(bytes: []const u8) bool {
    if (bytes.len == 0) return false; // .no (rsi==0)
    const b0 = bytes[0];

    if (b0 == 0xC2) {
        // .check_c2 — middle dot U+00B7 = C2 B7 (2 bytes).
        if (bytes.len < 2) return false;
        return bytes[1] == 0xB7;
    }

    if (b0 != 0xE2) return false;
    if (bytes.len < 3) return false; // .no (rsi < 3)

    const b1 = bytes[1];
    if (b1 == 0x9C) {
        // E2 9C A0..BF  (U+2720..U+273F portion).
        return bytes[2] >= 0xA0 and bytes[2] <= 0xBF;
    }
    if (b1 == 0x9D) {
        // E2 9D 80..A7  (U+2740..U+2767 portion).
        return bytes[2] >= 0x80 and bytes[2] <= 0xA7;
    }
    if (b1 == 0x8F) {
        // E2 8F BA  (U+23FA record glyph).
        return bytes[2] == 0xBA;
    }
    return false;
}

/// Strip leading whitespace (space / TAB / CR) from a line, mirroring the
/// oracle's .trim_lead loop (status.inc:108-121).
fn trimLeading(line: []const u8) []const u8 {
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (c != ' ' and c != 0x09 and c != 0x0D) break;
    }
    return line[i..];
}

/// paneStatusFromBuf (status.inc:78) — classify a capture buffer.
///
/// Splits `buf` on '\n'. For each line, after trimming leading whitespace,
/// records whether it is Working (spinner glyph at start AND ellipsis present)
/// or Input-select (contains "❯" followed by a digit, skipping spaces). After
/// the scan, if the last non-empty trimmed line contains "Esc to cancel" the
/// result is Input regardless. Otherwise Working > Input-select > Idle.
pub fn paneStatusFromBuf(buf: []const u8) u64 {
    var saw_working = false;
    var saw_input_select = false;
    var last_nonempty: []const u8 = buf[0..0];

    var cursor: usize = 0;
    while (cursor < buf.len) {
        // Find end of line [start, eol).
        const start = cursor;
        var eol = cursor;
        while (eol < buf.len and buf[eol] != 0x0A) : (eol += 1) {}

        const trimmed = trimLeading(buf[start..eol]);
        cursor = eol;

        if (trimmed.len != 0) {
            last_nonempty = trimmed;

            // Working: spinner at trim_start AND ellipsis somewhere on the line.
            if (isSpinnerUtf8(trimmed) and str.strstr(trimmed, ELLIPSIS) != null) {
                saw_working = true;
            }

            // Input-select: "❯" then a digit (skipping spaces/TAB).
            if (str.strstr(trimmed, CHEVRON)) |after_chev_full| {
                const rest = after_chev_full[CHEVRON.len..]; // skip past the 3-byte ❯
                var j: usize = 0;
                while (j < rest.len) : (j += 1) {
                    const c = rest[j];
                    if (c == ' ' or c == 0x09) continue;
                    if (c >= '0' and c <= '9') saw_input_select = true;
                    break; // first non-space decides
                }
            }
        }

        // .line_advance — step over the '\n' (if any).
        if (cursor >= buf.len) break;
        cursor += 1;
    }

    // Last non-empty line "Esc to cancel" → Input (status.inc:193-205).
    if (last_nonempty.len != 0 and str.strstr(last_nonempty, MARKER_ESC) != null) {
        return layout.STATUS_INPUT;
    }
    if (saw_working) return layout.STATUS_WORKING;
    if (saw_input_select) return layout.STATUS_INPUT;
    return layout.STATUS_IDLE;
}

/// classifyPaneStatus (status.inc:228) — shell `tmux capture-pane -t <id> -p`
/// into the arena's CPS_OUT region (16 KB) and classify it. Any spawn failure
/// classifies as Idle (status.inc:243-275). `New` is phantom and never
/// returned on the live path.
pub fn classifyPaneStatus(pane_id: []const u8) u64 {
    // Copy pane_id into a NUL-terminated buffer for argv.
    var id_buf: [256]u8 = undefined;
    if (pane_id.len + 1 > id_buf.len) return layout.STATUS_IDLE;
    @memcpy(id_buf[0..pane_id.len], pane_id);
    id_buf[pane_id.len] = 0;
    const id_z: [*:0]const u8 = @ptrCast(&id_buf);

    // argv: ["/usr/bin/tmux", "capture-pane", "-t", "<id>", "-p", NULL]
    const path_tmux: [*:0]const u8 = "/usr/bin/tmux";
    const arg_cap: [*:0]const u8 = "capture-pane";
    const arg_t: [*:0]const u8 = "-t";
    const arg_p: [*:0]const u8 = "-p";
    const argv = [_:null]?[*:0]const u8{ path_tmux, arg_cap, arg_t, id_z, arg_p };

    const out = arena.g.cpsBuf();
    switch (proc.execCapture(path_tmux, &argv, out)) {
        .err => return layout.STATUS_IDLE, // .idle (spawn failed)
        .ok => |r| return paneStatusFromBuf(out[0..r.bytes]),
    }
}

// ── tests ────────────────────────────────────────────────────────────────────

test "status.classify" {
    // Port of tests/test_pane_status.asm (the pure paneStatusFromBuf path; the
    // exec wrapper classifyPaneStatus needs a real tmux and is exercised live).
    const expectEqual = std.testing.expectEqual;
    const W = layout.STATUS_WORKING;
    const I = layout.STATUS_INPUT;
    const IDLE = layout.STATUS_IDLE;

    // 1. plain idle pane.
    try expectEqual(IDLE, paneStatusFromBuf("$ ls\nREADME.md  src\n"));

    // 2. "Esc to cancel" on the last non-empty line → Input.
    try expectEqual(I, paneStatusFromBuf("> Some prompt\nPress Esc to cancel\n"));

    // 3. ✽ spinner (E2 9C BD) + ellipsis at end → Working.
    try expectEqual(W, paneStatusFromBuf(
        "Some output\n\xE2\x9C\xBD Thinking\xE2\x80\xA6\n",
    ));

    // 4. ⏺ record glyph (E2 8F BA) + ellipsis high in the pane → Working.
    try expectEqual(W, paneStatusFromBuf(
        "\xE2\x8F\xBA Generating\xE2\x80\xA6\nlots of\ntool output\n$ \n",
    ));

    // 5. spinner without ellipsis is NOT working.
    try expectEqual(IDLE, paneStatusFromBuf("\xE2\x9C\xBD just a spinner\n"));

    // 6. ❯ (E2 9D AF) <digit> selection prompt → Input.
    try expectEqual(I, paneStatusFromBuf(
        "Choose:\n\xE2\x9D\xAF 1. yes\n  2. no\n",
    ));

    // 7. ellipsis present without spinner is NOT working.
    try expectEqual(IDLE, paneStatusFromBuf(
        "plain text with ellipsis \xE2\x80\xA6\n",
    ));

    // 8. zero-len buffer → Idle.
    try expectEqual(IDLE, paneStatusFromBuf(""));

    // is_spinner_utf8 direct coverage (ranges from status.inc:22-69).
    try std.testing.expect(isSpinnerUtf8("\xE2\x9C\xBD")); // ✽ U+273D
    try std.testing.expect(isSpinnerUtf8("\xE2\x8F\xBA")); // ⏺ U+23FA
    try std.testing.expect(isSpinnerUtf8("\xC2\xB7")); // · U+00B7
    try std.testing.expect(isSpinnerUtf8("\xE2\x9D\xA7")); // ✧ U+2767, top of 9D range
    try std.testing.expect(!isSpinnerUtf8("\xE2\x9D\xAF")); // ❯ U+276F = AF > A7 → not a spinner
    try std.testing.expect(!isSpinnerUtf8("\xE2\x9C\x9F")); // 9C below A0 → no
    try std.testing.expect(!isSpinnerUtf8("\xE2\x9D\xA8")); // 9D above A7 → no
    try std.testing.expect(!isSpinnerUtf8("\xE2\x8F\xBB")); // 8F not BA → no
    try std.testing.expect(!isSpinnerUtf8("a")); // ASCII → no
    try std.testing.expect(!isSpinnerUtf8("")); // empty → no
    try std.testing.expect(!isSpinnerUtf8("\xE2\x9C")); // truncated → no
    try std.testing.expect(!isSpinnerUtf8("\xC2")); // truncated C2 → no
}

comptime {
    // Layer contract: status codes and the CPS region come from layout.zig.
    std.debug.assert(layout.STATUS_WORKING == 1);
    std.debug.assert(layout.STATUS_INPUT == 2);
    std.debug.assert(layout.STATUS_IDLE == 3);
    std.debug.assert(layout.CPS_OUT_BYTES >= 16384);
}
