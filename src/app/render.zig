//! render.zig — the RENDER layer (PLAN.md §2.2 / §3.4, Phase 4).
//!
//! A PURE buffer-builder: every function appends ANSI + text bytes into a
//! caller-provided `[]u8` and returns the number of bytes written. There are NO
//! syscalls here, so the output is fully byte-assertable in unit tests; main()
//! is responsible for `sys_write`-ing the assembled buffer to fd 1.
//!
//! Port target: the FASM oracle `redraw` / `draw_row`
//! (`src/fast_recon.asm:646-1076`), the ANSI / padding data
//! (`src/_data.inc:184-206`, `src/fast_recon.asm:1088-1120`), and the rendering
//! contract documented in PLAN.md §3.4. Each row's fields are read through the
//! `layout.zig` ROW_OFF_*/INFO_OFF_* offsets exactly as draw_row does; the
//! git_info sub-record offsets (GIT_OFF_*) mirror `src/app/git_info.inc:14-19`.
//!
//! Reused seams: layout.zig (offsets/widths), os/term.zig (ANSI byte strings),
//! core/num.zig (formatU64), app/format_tokens.zig, app/timefmt.zig
//! (formatRelative), app/model.zig (modelDisplayName / modelContextWindow).

const std = @import("std");
const layout = @import("../layout.zig");
const num = @import("../core/num.zig");
const term = @import("../os/term.zig");
const fmt_tokens = @import("format_tokens.zig");
const timefmt = @import("timefmt.zig");
const model = @import("model.zig");

// Dependency anchor: pin the LAYER-0 layout contract this module builds on.
comptime {
    std.debug.assert(layout.MAX_PANES > 0);
    std.debug.assert(layout.ROW_VISIBLE_COLS == 4 + 17 + 25 + 11 + 13 + 15 + 12);
}

// ── git_info sub-record offsets (git_info.inc:14-19) ─────────────────────────
// The git_info struct is embedded at ROW_OFF_GIT inside each row record; these
// are byte offsets within that 256-byte span, read raw exactly as draw_row does.
const GIT_OFF_REPO_LEN: usize = 0;
const GIT_OFF_DIR_LEN: usize = 8;
const GIT_OFF_BR_LEN: usize = 16;
const GIT_OFF_REPO_BUF: usize = 24;
const GIT_OFF_DIR_BUF: usize = 88;
const GIT_OFF_BR_BUF: usize = 216;

// ── padding / message / status byte-strings (fast_recon.asm:1088-1120) ───────

/// 32 spaces (pad_sp, _data.inc:1094) — used to right-pad short cells.
const pad_sp = [_]u8{' '} ** 32;
/// dash + 31 spaces (pad_dash, _data.inc:1095) — the "absent" cell.
const pad_dash = [_]u8{'-'} ++ [_]u8{' '} ** 31;
/// `(no claude panes)` (msg_empty, fast_recon.asm:1088).
const msg_empty = "(no claude panes)";
/// ` j/k move  x kill  q quit` (hint, fast_recon.asm:1091).
const hint = " j/k move  x kill  q quit";

const ESC = 0x1B;

// Project segment colors (_data.inc:1113-1120). fg-only resets (39m, NOT 0m) so
// the selection bg survives (HANDOFF.md:133-135).
const proj_dimcolon = [_]u8{ ESC, '[', '9', '0', 'm', ':', ':', ESC, '[', '3', '9', 'm' };
const proj_cyan = [_]u8{ ESC, '[', '3', '6', 'm' };
const proj_green = [_]u8{ ESC, '[', '3', '2', 'm' };
const proj_reset = [_]u8{ ESC, '[', '3', '9', 'm' };

// Status strings: ANSI fg-color + "● <label>" + fg-reset (39m), padded to 11
// visible cols (fast_recon.asm:1104-1111). UTF-8 bullet "●" = E2 97 8F.
const st_working = [_]u8{ ESC, '[', '3', '2', 'm', 0xE2, 0x97, 0x8F, ' ', 'W', 'o', 'r', 'k', 'i', 'n', 'g', ESC, '[', '3', '9', 'm', ' ', ' ' };
const st_input = [_]u8{ ESC, '[', '3', '3', 'm', 0xE2, 0x97, 0x8F, ' ', 'I', 'n', 'p', 'u', 't', ESC, '[', '3', '9', 'm', ' ', ' ', ' ', ' ' };
const st_new = [_]u8{ ESC, '[', '3', '4', 'm', 0xE2, 0x97, 0x8F, ' ', 'N', 'e', 'w', ESC, '[', '3', '9', 'm', ' ', ' ', ' ', ' ', ' ', ' ' };
const st_idle = [_]u8{ ESC, '[', '9', '0', 'm', 0xE2, 0x97, 0x8F, ' ', 'I', 'd', 'l', 'e', ESC, '[', '3', '9', 'm', ' ', ' ', ' ', ' ', ' ' };

/// Largest fixed pad span the render math ever needs in one shot: the
/// full-width selection pad is capped at 256 (fast_recon.asm:704-706).
const PAD_LONG_MAX: usize = 256;

// ── low-level append primitives ──────────────────────────────────────────────

/// Append the bytes of `src` into `buf` starting at `*pos`, advancing `*pos`.
fn put(buf: []u8, pos: *usize, src: []const u8) void {
    std.debug.assert(buf.len >= pos.* + src.len);
    @memcpy(buf[pos.*..][0..src.len], src);
    pos.* += src.len;
}

/// Append `n` copies of `byte` into `buf` (capped writer for padding).
fn putRepeat(buf: []u8, pos: *usize, byte: u8, n: usize) void {
    std.debug.assert(buf.len >= pos.* + n);
    @memset(buf[pos.*..][0..n], byte);
    pos.* += n;
}

/// Append `ESC[<row>;<col>H` (term_move, term.inc:205-232; 1-based).
fn putMove(buf: []u8, pos: *usize, row: u64, col: u64) void {
    put(buf, pos, &[_]u8{ ESC, '[' });
    pos.* += num.formatU64(buf[pos.*..], row);
    put(buf, pos, &[_]u8{';'});
    pos.* += num.formatU64(buf[pos.*..], col);
    put(buf, pos, &[_]u8{'H'});
}

// ── row-field raw readers (read through layout offsets, as draw_row does) ─────

inline fn readQword(rec: []const u8, off: usize) u64 {
    return std.mem.readInt(u64, rec[off..][0..8], .little);
}

/// Return the substring after the last '/' in `s`; the whole string if none
/// (_basename, git_info.inc:44-61).
fn basename(s: []const u8) []const u8 {
    var i: usize = s.len;
    while (i > 0) : (i -= 1) {
        if (s[i - 1] == '/') return s[i..];
    }
    return s;
}

// ── public API ───────────────────────────────────────────────────────────────

/// buildRow — render a single row's seven columns into `buf`, returning bytes
/// written (draw_row, fast_recon.asm:752-1076). Does NOT emit the cursor move,
/// the selection background, or the full-width pad — buildScreen wraps those.
///
///   display_idx — 0-based display index; the `#` column shows `display_idx+1`.
///   row_rec     — the ROW_BYTES record for this pane (ROW_OFF_* fields).
///   pane_rec    — the PANE_REC_BYTES record (PANE_OFF_NAME_* fields).
///   now_secs    — current epoch seconds (for the Last/relative column).
pub fn buildRow(
    buf: []u8,
    display_idx: usize,
    row_rec: []const u8,
    pane_rec: []const u8,
    now_secs: i64,
) usize {
    var pos: usize = 0;
    var scratch: [64]u8 = undefined;

    // --- # (right-padded to width 4) — fast_recon.asm:771-787 ---
    {
        const n = num.formatU64(&scratch, @as(u64, display_idx) + 1);
        put(buf, &pos, scratch[0..n]);
        if (layout.COL_NUM_W > n) putRepeat(buf, &pos, ' ', layout.COL_NUM_W - n);
    }

    // --- Session: name truncated to 16, padded to 17 — asm:789-806 ---
    {
        const name_ptr = readQword(pane_rec, layout.PANE_OFF_NAME_PTR);
        const name_len = readQword(pane_rec, layout.PANE_OFF_NAME_LEN);
        const name: []const u8 = if (name_ptr == 0 or name_len == 0)
            &[_]u8{}
        else
            @as([*]const u8, @ptrFromInt(name_ptr))[0..name_len];
        const shown = @min(name.len, 16);
        put(buf, &pos, name[0..shown]);
        if (layout.COL_SESSION_W > shown) putRepeat(buf, &pos, ' ', layout.COL_SESSION_W - shown);
    }

    // --- Project: "{repo}::{dir}::{branch}" colored, visible width 25 —
    //     asm:808-920; basename fallback trunc24/pad25; `-` pad25. ---
    {
        const git = row_rec[layout.ROW_OFF_GIT..];
        const repo_len = readQword(git, GIT_OFF_REPO_LEN);
        if (repo_len != 0) {
            var visible: usize = 0;
            // repo name (plain)
            const repo = git[GIT_OFF_REPO_BUF..][0..repo_len];
            put(buf, &pos, repo);
            visible += repo_len;
            // "::{dir}" — dim "::", cyan dir, fg reset (asm:861-885)
            const dir_len = readQword(git, GIT_OFF_DIR_LEN);
            if (dir_len != 0) {
                put(buf, &pos, &proj_dimcolon);
                visible += 2;
                put(buf, &pos, &proj_cyan);
                put(buf, &pos, git[GIT_OFF_DIR_BUF..][0..dir_len]);
                visible += dir_len;
                put(buf, &pos, &proj_reset);
            }
            // "::{branch}" — dim "::", green branch, fg reset (asm:887-911)
            const br_len = readQword(git, GIT_OFF_BR_LEN);
            if (br_len != 0) {
                put(buf, &pos, &proj_dimcolon);
                visible += 2;
                put(buf, &pos, &proj_green);
                put(buf, &pos, git[GIT_OFF_BR_BUF..][0..br_len]);
                visible += br_len;
                put(buf, &pos, &proj_reset);
            }
            if (layout.COL_PROJECT_W > visible) putRepeat(buf, &pos, ' ', layout.COL_PROJECT_W - visible);
        } else {
            // No git info: basename(cwd) trunc24/pad25, or `-` pad25.
            const cwd_len = readQword(row_rec, layout.ROW_OFF_CWD_LEN);
            if (cwd_len != 0) {
                const cwd = row_rec[layout.ROW_OFF_CWD..][0..cwd_len];
                const bn = basename(cwd);
                const shown = @min(bn.len, 24);
                put(buf, &pos, bn[0..shown]);
                if (layout.COL_PROJECT_W > shown) putRepeat(buf, &pos, ' ', layout.COL_PROJECT_W - shown);
            } else {
                put(buf, &pos, pad_dash[0..25]); // dash + 24 spaces = 25
            }
        }
    }

    // --- Status: color + "● Label" + reset, padded to 11 visible — asm:922-953.
    //     New (0) kept for byte-parity; phantom in the live path. ---
    {
        const status = readQword(row_rec, layout.ROW_OFF_STATUS);
        const s: []const u8 = switch (status) {
            layout.STATUS_WORKING => &st_working,
            layout.STATUS_INPUT => &st_input,
            layout.STATUS_NEW => &st_new,
            else => &st_idle, // STATUS_IDLE and any unknown
        };
        put(buf, &pos, s);
    }

    // --- Model: display name trunc12/pad13, or `-` pad13 — asm:955-986 ---
    {
        const info = row_rec[layout.ROW_OFF_INFO..];
        const model_len = readQword(info, layout.INFO_OFF_MODEL_LEN);
        if (model_len != 0) {
            const id = info[layout.INFO_OFF_MODEL_BUF..][0..model_len];
            const n0 = model.modelDisplayName(id, &scratch);
            const shown = @min(n0, 12);
            put(buf, &pos, scratch[0..shown]);
            if (layout.COL_MODEL_W > shown) putRepeat(buf, &pos, ' ', layout.COL_MODEL_W - shown);
        } else {
            put(buf, &pos, pad_dash[0..13]); // dash + 12 spaces
        }
    }

    // --- Context: format_tokens cap14/pad15; gate used>0 OR ts_len!=0; else
    //     `-` pad15 — asm:988-1035 ---
    {
        const info = row_rec[layout.ROW_OFF_INFO..];
        const used = readQword(info, layout.INFO_OFF_INPUT) + readQword(info, layout.INFO_OFF_OUTPUT);
        const model_len = readQword(info, layout.INFO_OFF_MODEL_LEN);
        const window: u64 = if (model_len != 0)
            model.modelContextWindow(info[layout.INFO_OFF_MODEL_BUF..][0..model_len])
        else
            model.DEFAULT_WINDOW; // no model id → default window (1M; was 200000)
        const ts_len = readQword(info, layout.INFO_OFF_TS_LEN);
        if (used > 0 or ts_len != 0) {
            const n0 = fmt_tokens.formatTokens(&scratch, used, window);
            const shown = @min(n0, 14);
            put(buf, &pos, scratch[0..shown]);
            if (layout.COL_CONTEXT_W > shown) putRepeat(buf, &pos, ' ', layout.COL_CONTEXT_W - shown);
        } else {
            put(buf, &pos, pad_dash[0..15]); // dash + 14 spaces
        }
    }

    // --- Last: format_relative cap12/pad12; ts_epoch==0 ⇒ 12 spaces —
    //     asm:1037-1069 ---
    {
        const ts_epoch = readQword(row_rec, layout.ROW_OFF_TS_EPOCH);
        if (ts_epoch != 0) {
            const n0 = timefmt.formatRelative(&scratch, now_secs, @intCast(ts_epoch));
            const shown = @min(n0, 12);
            put(buf, &pos, scratch[0..shown]);
            if (layout.COL_LAST_W > shown) putRepeat(buf, &pos, ' ', layout.COL_LAST_W - shown);
        } else {
            putRepeat(buf, &pos, ' ', 12);
        }
    }

    return pos;
}

/// A view over the per-pane records the screen builder walks. `display_idx`
/// indexes into both slices in display order (the caller has already resolved
/// the sort order, mirroring draw_row's sort_order lookup).
pub const RowSource = struct {
    /// row_rec(i) — the ROW_BYTES record for display index `i`.
    rowRec: *const fn (ctx: *const anyopaque, i: usize) []const u8,
    /// pane_rec(i) — the PANE_REC_BYTES record for display index `i`.
    paneRec: *const fn (ctx: *const anyopaque, i: usize) []const u8,
    ctx: *const anyopaque,
};

/// buildScreen — assemble the full redraw into `buf`, returning bytes written
/// (redraw, fast_recon.asm:646-743). Layout:
///   - clear screen `ESC[2J ESC[H`;
///   - header at row1col1 in turquoise (`ESC[38;5;51m` … `ESC[39m`);
///   - if no panes: `(no claude panes)` at row3col3;
///   - else: one row per pane from terminal row 2, selected row wrapped in
///     `ESC[48;5;238m` … `ESC[49m` and padded full-width with
///     `min(term_cols - ROW_VISIBLE_COLS, 256)` spaces;
///   - footer ` j/k move  x kill  q quit` at row (n==0 ? 4 : n+3).
///
///   header_line — pre-built header text (header.buildHeader output).
///   n_panes     — number of panes; 0 ⇒ empty state.
///   sel         — 0-based selected display index (highlighted).
///   term_cols   — terminal width, for the full-width selection pad.
pub fn buildScreen(
    buf: []u8,
    header_line: []const u8,
    n_panes: usize,
    sel: usize,
    term_cols: u32,
    src: RowSource,
    now_secs: i64,
) usize {
    var pos: usize = 0;

    // Clear screen (asm:654).
    put(buf, &pos, &term.esc_clear);

    // Header at row1col1 in turquoise (asm:656-664).
    putMove(buf, &pos, 1, 1);
    put(buf, &pos, &term.esc_fg_turquoise);
    put(buf, &pos, header_line);
    put(buf, &pos, &term.esc_fg_default);

    if (n_panes == 0) {
        // Empty state at row3col3 (asm:667-676).
        putMove(buf, &pos, 3, 3);
        put(buf, &pos, msg_empty);
    } else {
        // Full-width selection pad count: min(term_cols - ROW_VISIBLE_COLS, 256),
        // floored at 0 (asm:701-706).
        const pad_n: usize = blk: {
            if (term_cols <= layout.ROW_VISIBLE_COLS) break :blk 0;
            const extra = @as(usize, term_cols) - layout.ROW_VISIBLE_COLS;
            break :blk @min(extra, PAD_LONG_MAX);
        };

        var i: usize = 0;
        while (i < n_panes) : (i += 1) {
            // Cursor at row (i+2) col1 (asm:688-692).
            putMove(buf, &pos, @as(u64, i) + 2, 1);
            const selected = (i == sel);
            if (selected) put(buf, &pos, &term.esc_sel_bg_on);
            pos += buildRow(buf[pos..], i, src.rowRec(src.ctx, i), src.paneRec(src.ctx, i), now_secs);
            // Pad to the terminal edge; visible only for the selected row
            // (asm:699-711).
            if (pad_n > 0) putRepeat(buf, &pos, ' ', pad_n);
            if (selected) put(buf, &pos, &term.esc_sel_bg_off);
        }
    }

    // Footer one blank line below the rows; row 4 when empty (asm:720-735).
    const footer_row: u64 = (if (n_panes == 0) @as(u64, 1) else @as(u64, n_panes)) + 3;
    putMove(buf, &pos, footer_row, 1);
    put(buf, &pos, hint);

    return pos;
}

// ── test fixtures ──────────────────────────────────────────────────────────

/// A synthetic row/pane backing store for the deterministic tests. Holds one
/// ROW_BYTES record and one PANE_REC_BYTES record plus owned name bytes, so the
/// PANE_OFF_NAME_PTR can be a live pointer.
const Fixture = struct {
    row: [layout.ROW_BYTES]u8 = [_]u8{0} ** layout.ROW_BYTES,
    pane: [layout.PANE_REC_BYTES]u8 = [_]u8{0} ** layout.PANE_REC_BYTES,
    name: [64]u8 = [_]u8{0} ** 64,

    fn setName(self: *Fixture, s: []const u8) void {
        @memcpy(self.name[0..s.len], s);
        std.mem.writeInt(u64, self.pane[layout.PANE_OFF_NAME_PTR..][0..8], @intFromPtr(&self.name[0]), .little);
        std.mem.writeInt(u64, self.pane[layout.PANE_OFF_NAME_LEN..][0..8], s.len, .little);
    }
    fn setQ(buf: []u8, off: usize, v: u64) void {
        std.mem.writeInt(u64, buf[off..][0..8], v, .little);
    }
    fn setRowQ(self: *Fixture, off: usize, v: u64) void {
        setQ(&self.row, off, v);
    }
    fn setInfoQ(self: *Fixture, off: usize, v: u64) void {
        setQ(self.row[layout.ROW_OFF_INFO..], off, v);
    }
    fn setInfoStr(self: *Fixture, off: usize, len_off: usize, s: []const u8) void {
        @memcpy(self.row[layout.ROW_OFF_INFO + off ..][0..s.len], s);
        self.setInfoQ(len_off, s.len);
    }
    fn setCwd(self: *Fixture, s: []const u8) void {
        @memcpy(self.row[layout.ROW_OFF_CWD..][0..s.len], s);
        self.setRowQ(layout.ROW_OFF_CWD_LEN, s.len);
    }
    fn setGitStr(self: *Fixture, buf_off: usize, len_off: usize, s: []const u8) void {
        @memcpy(self.row[layout.ROW_OFF_GIT + buf_off ..][0..s.len], s);
        setQ(self.row[layout.ROW_OFF_GIT..], len_off, s.len);
    }

    fn singleSource(self: *const Fixture) RowSource {
        const Fns = struct {
            fn rowRec(ctx: *const anyopaque, _: usize) []const u8 {
                const f: *const Fixture = @ptrCast(@alignCast(ctx));
                return &f.row;
            }
            fn paneRec(ctx: *const anyopaque, _: usize) []const u8 {
                const f: *const Fixture = @ptrCast(@alignCast(ctx));
                return &f.pane;
            }
        };
        return .{ .rowRec = Fns.rowRec, .paneRec = Fns.paneRec, .ctx = self };
    }
};

// ── tests ────────────────────────────────────────────────────────────────────

test "render.header" {
    const t = std.testing;
    var buf: [4096]u8 = undefined;
    var f = Fixture{};
    const header_line = "HEADER-LABELS"; // stand-in; render copies it verbatim
    const n = buildScreen(&buf, header_line, 0, 0, 80, f.singleSource(), 0);
    const out = buf[0..n];

    // Clear screen, then move to 1;1, then turquoise + header + fg-default.
    var pos: usize = 0;
    try t.expectEqualSlices(u8, &term.esc_clear, out[pos .. pos + term.esc_clear.len]);
    pos += term.esc_clear.len;
    const move11 = [_]u8{ ESC, '[', '1', ';', '1', 'H' };
    try t.expectEqualSlices(u8, &move11, out[pos .. pos + move11.len]);
    pos += move11.len;
    try t.expectEqualSlices(u8, &term.esc_fg_turquoise, out[pos .. pos + term.esc_fg_turquoise.len]);
    pos += term.esc_fg_turquoise.len;
    try t.expectEqualSlices(u8, header_line, out[pos .. pos + header_line.len]);
    pos += header_line.len;
    try t.expectEqualSlices(u8, &term.esc_fg_default, out[pos .. pos + term.esc_fg_default.len]);
}

test "render.row_columns" {
    const t = std.testing;
    var buf: [4096]u8 = undefined;
    var f = Fixture{};

    // Fully-populated synthetic row: session, git project, working status,
    // known model, tokens, recent activity.
    f.setName("sess");
    f.setGitStr(GIT_OFF_REPO_BUF, GIT_OFF_REPO_LEN, "repo");
    f.setGitStr(GIT_OFF_DIR_BUF, GIT_OFF_DIR_LEN, "sub");
    f.setGitStr(GIT_OFF_BR_BUF, GIT_OFF_BR_LEN, "main");
    f.setRowQ(layout.ROW_OFF_STATUS, layout.STATUS_WORKING);
    f.setInfoStr(layout.INFO_OFF_MODEL_BUF, layout.INFO_OFF_MODEL_LEN, "claude-opus-4-7");
    f.setInfoQ(layout.INFO_OFF_INPUT, 30000);
    f.setInfoQ(layout.INFO_OFF_OUTPUT, 5000);
    f.setInfoStr(layout.INFO_OFF_TS_BUF, layout.INFO_OFF_TS_LEN, "2026-05-29T00:00:00.000Z");
    f.setRowQ(layout.ROW_OFF_TS_EPOCH, 1000);

    const n = buildRow(&buf, 0, &f.row, &f.pane, 1000 + 120); // 2m ago
    const out = buf[0..n];

    var pos: usize = 0;
    // # = "1   " (width 4)
    try t.expectEqualSlices(u8, "1   ", out[pos .. pos + 4]);
    pos += 4;
    // Session = "sess" + 13 spaces (width 17)
    try t.expectEqualSlices(u8, "sess" ++ " " ** 13, out[pos .. pos + 17]);
    pos += 17;
    // Project = "repo" + dimcolon + cyan + "sub" + reset + dimcolon + green +
    //           "main" + reset, then pad to 25 visible (visible = 4+2+3+2+4=15).
    try t.expectEqualSlices(u8, "repo", out[pos .. pos + 4]);
    pos += 4;
    try t.expectEqualSlices(u8, &proj_dimcolon, out[pos .. pos + proj_dimcolon.len]);
    pos += proj_dimcolon.len;
    try t.expectEqualSlices(u8, &proj_cyan, out[pos .. pos + proj_cyan.len]);
    pos += proj_cyan.len;
    try t.expectEqualSlices(u8, "sub", out[pos .. pos + 3]);
    pos += 3;
    try t.expectEqualSlices(u8, &proj_reset, out[pos .. pos + proj_reset.len]);
    pos += proj_reset.len;
    try t.expectEqualSlices(u8, &proj_dimcolon, out[pos .. pos + proj_dimcolon.len]);
    pos += proj_dimcolon.len;
    try t.expectEqualSlices(u8, &proj_green, out[pos .. pos + proj_green.len]);
    pos += proj_green.len;
    try t.expectEqualSlices(u8, "main", out[pos .. pos + 4]);
    pos += 4;
    try t.expectEqualSlices(u8, &proj_reset, out[pos .. pos + proj_reset.len]);
    pos += proj_reset.len;
    // pad: 25 - 15 = 10 spaces
    try t.expectEqualSlices(u8, " " ** 10, out[pos .. pos + 10]);
    pos += 10;
    // Status = working string verbatim (already 11 visible)
    try t.expectEqualSlices(u8, &st_working, out[pos .. pos + st_working.len]);
    pos += st_working.len;
    // Model = "Opus 4.7" + 5 spaces (width 13)
    try t.expectEqualSlices(u8, "Opus 4.7" ++ " " ** 5, out[pos .. pos + 13]);
    pos += 13;
    // Context = format_tokens(35000, 1000000) = "35k / 1M" then pad to 15
    {
        var ctx: [32]u8 = undefined;
        const cn = fmt_tokens.formatTokens(&ctx, 35000, 1_000_000);
        try t.expectEqualSlices(u8, ctx[0..cn], out[pos .. pos + cn]);
        pos += cn;
        for (out[pos .. pos + (15 - cn)]) |b| try t.expectEqual(@as(u8, ' '), b);
        pos += 15 - cn;
    }
    // Last = "2m ago" + pad to 12
    try t.expectEqualSlices(u8, "2m ago", out[pos .. pos + 6]);
    pos += 6;
    try t.expectEqualSlices(u8, " " ** 6, out[pos .. pos + 6]);
    pos += 6;

    // Exact total visible width parity check is implicit via offsets; ensure we
    // consumed exactly the bytes we asserted.
    try t.expectEqual(n, pos);
}

test "render.selection_bg" {
    const t = std.testing;
    var buf: [4096]u8 = undefined;
    var f = Fixture{};
    f.setName("a");
    f.setRowQ(layout.ROW_OFF_STATUS, layout.STATUS_IDLE);

    // pad = min(term_cols - ROW_VISIBLE_COLS, 256). ROW_VISIBLE_COLS = 97, so
    // term_cols=120 ⇒ pad = 23.
    const term_cols: u32 = 120;
    const n = buildScreen(&buf, "H", 1, 0, term_cols, f.singleSource(), 0);
    const out = buf[0..n];

    // The selected row must contain sel_bg_on before its content and sel_bg_off
    // after, with exactly `min(term_cols-ROW_VISIBLE_COLS,256)` pad spaces just
    // before sel_bg_off.
    const on = std.mem.indexOf(u8, out, &term.esc_sel_bg_on) orelse return error.NoBgOn;
    const off = std.mem.indexOf(u8, out, &term.esc_sel_bg_off) orelse return error.NoBgOff;
    try t.expect(on < off);

    const expected_pad: usize = @min(term_cols - layout.ROW_VISIBLE_COLS, 256);
    try t.expectEqual(@as(usize, 23), expected_pad);
    // Immediately before sel_bg_off there must be `expected_pad` spaces.
    const pad_start = off - expected_pad;
    for (out[pad_start..off]) |b| try t.expectEqual(@as(u8, ' '), b);
    // The byte before the pad block is NOT a trailing pad we expected (it is the
    // Last column's content/padding); just assert the count boundary is right by
    // confirming the byte at pad_start-1 belongs to the row, not bg_off.
    try t.expect(pad_start >= on);

    // Edge: when term_cols <= ROW_VISIBLE_COLS, no extra pad is emitted.
    const n2 = buildScreen(&buf, "H", 1, 0, 69, f.singleSource(), 0);
    const out2 = buf[0..n2];
    const off2 = std.mem.indexOf(u8, out2, &term.esc_sel_bg_off) orelse return error.NoBgOff2;
    // The Last column is 12 spaces (ts_epoch==0); sel_bg_off follows the row
    // content directly with no extra full-width pad. Verify by reconstructing.
    var rbuf: [256]u8 = undefined;
    const rn = buildRow(&rbuf, 0, &f.row, &f.pane, 0);
    const on2 = std.mem.indexOf(u8, out2, &term.esc_sel_bg_on).?;
    try t.expectEqual(rn, off2 - (on2 + term.esc_sel_bg_on.len));
}

test "render.truncation" {
    const t = std.testing;
    var buf: [4096]u8 = undefined;
    var f = Fixture{};

    // Session > 16 ⇒ clamp to 16 (then pad to 17 leaves 1 space).
    f.setName("0123456789ABCDEFGHIJ"); // 20 chars
    // Project basename > 24 ⇒ clamp to 24 (no git info, use cwd basename).
    f.setCwd("/x/this-is-a-very-long-directory-name-xyz"); // basename 33 chars
    f.setRowQ(layout.ROW_OFF_STATUS, layout.STATUS_IDLE);
    // Model > 12 ⇒ clamp to 12 (unknown id echoed verbatim).
    f.setInfoStr(layout.INFO_OFF_MODEL_BUF, layout.INFO_OFF_MODEL_LEN, "supercalifragilistic-model");
    // Context > 14 ⇒ clamp to 14. Use huge used to overflow the cell.
    f.setInfoQ(layout.INFO_OFF_INPUT, 123456789000);
    f.setInfoQ(layout.INFO_OFF_OUTPUT, 0);
    // Last > 12: an enormous days value. ts_epoch far in past.
    f.setRowQ(layout.ROW_OFF_TS_EPOCH, 1);

    // "Nd ago" must exceed 12 visible chars: 8-digit day count ("99999999d ago"
    // = 13 chars) so the cell truly overflows and clamps to 12.
    const now: i64 = 1 + 99_999_999 * 86400;
    const n = buildRow(&buf, 0, &f.row, &f.pane, now);
    const out = buf[0..n];

    var pos: usize = 4; // skip # column
    // Session: exactly first 16 chars then 1 space (width 17).
    try t.expectEqualSlices(u8, "0123456789ABCDEF", out[pos .. pos + 16]);
    pos += 16;
    try t.expectEqual(@as(u8, ' '), out[pos]);
    pos += 1;
    // Project: basename clamped to 24 chars then 1 pad space (width 25).
    const bn = "this-is-a-very-long-dire"; // first 24 of "this-is-a-very-long-directory-name-xyz"
    try t.expectEqualSlices(u8, bn, out[pos .. pos + 24]);
    pos += 24;
    try t.expectEqual(@as(u8, ' '), out[pos]);
    pos += 1;
    // Status idle (skip past it).
    try t.expectEqualSlices(u8, &st_idle, out[pos .. pos + st_idle.len]);
    pos += st_idle.len;
    // Model: clamped to 12 chars then 1 pad space (width 13).
    try t.expectEqualSlices(u8, "supercalifra", out[pos .. pos + 12]);
    pos += 12;
    try t.expectEqual(@as(u8, ' '), out[pos]);
    pos += 1;
    // Context: clamped to 14 bytes then 1 pad space (width 15).
    var ctxbuf: [32]u8 = undefined;
    // Unknown model id ("supercalifra…") → DEFAULT_WINDOW (1M); must match the
    // window the render path uses, not a hardcoded legacy 200000.
    const cn = fmt_tokens.formatTokens(&ctxbuf, 123456789000, model.DEFAULT_WINDOW);
    try t.expect(cn > 14); // precondition: the cell really overflows
    try t.expectEqualSlices(u8, ctxbuf[0..14], out[pos .. pos + 14]);
    pos += 14;
    try t.expectEqual(@as(u8, ' '), out[pos]);
    pos += 1;
    // Last: clamped to 12 bytes (no pad — value fills the cell).
    var lbuf: [32]u8 = undefined;
    const ln = timefmt.formatRelative(&lbuf, now, 1);
    try t.expect(ln > 12);
    try t.expectEqualSlices(u8, lbuf[0..12], out[pos .. pos + 12]);
    pos += 12;
    try t.expectEqual(n, pos);
}

test "render.padding" {
    const t = std.testing;
    var buf: [4096]u8 = undefined;
    var f = Fixture{};

    // Short cells: each must be right-padded to its exact width.
    f.setName("s"); // 1 char ⇒ pad to 17
    f.setRowQ(layout.ROW_OFF_STATUS, layout.STATUS_IDLE);
    // No git, no cwd ⇒ Project = "-" padded to 25 (dash + 24 spaces).
    // No model ⇒ "-" padded to 13.
    // used==0 and ts_len==0 ⇒ Context = "-" padded to 15.
    // ts_epoch==0 ⇒ Last = 12 spaces.

    const n = buildRow(&buf, 0, &f.row, &f.pane, 0);
    const out = buf[0..n];

    var pos: usize = 0;
    // # column "1" + 3 spaces.
    try t.expectEqualSlices(u8, "1   ", out[pos .. pos + 4]);
    pos += 4;
    // Session "s" + 16 spaces = 17.
    try t.expectEqualSlices(u8, "s" ++ " " ** 16, out[pos .. pos + 17]);
    pos += 17;
    // Project "-" + 24 spaces = 25.
    try t.expectEqualSlices(u8, "-" ++ " " ** 24, out[pos .. pos + 25]);
    pos += 25;
    // Status idle string (11 visible).
    try t.expectEqualSlices(u8, &st_idle, out[pos .. pos + st_idle.len]);
    pos += st_idle.len;
    // Model "-" + 12 spaces = 13.
    try t.expectEqualSlices(u8, "-" ++ " " ** 12, out[pos .. pos + 13]);
    pos += 13;
    // Context "-" + 14 spaces = 15.
    try t.expectEqualSlices(u8, "-" ++ " " ** 14, out[pos .. pos + 15]);
    pos += 15;
    // Last 12 spaces.
    try t.expectEqualSlices(u8, " " ** 12, out[pos .. pos + 12]);
    pos += 12;
    try t.expectEqual(n, pos);
}

test "render.footer" {
    const t = std.testing;
    var buf: [4096]u8 = undefined;
    var f = Fixture{};
    f.setName("a");
    f.setRowQ(layout.ROW_OFF_STATUS, layout.STATUS_IDLE);

    // 3 panes ⇒ footer at row (3 + 3) = 6, col 1, then the hint bytes.
    const Multi = struct {
        f: *Fixture,
        fn rowRec(ctx: *const anyopaque, _: usize) []const u8 {
            const m: *const @This() = @ptrCast(@alignCast(ctx));
            return &m.f.row;
        }
        fn paneRec(ctx: *const anyopaque, _: usize) []const u8 {
            const m: *const @This() = @ptrCast(@alignCast(ctx));
            return &m.f.pane;
        }
    };
    var m = Multi{ .f = &f };
    const src = RowSource{ .rowRec = Multi.rowRec, .paneRec = Multi.paneRec, .ctx = &m };

    const n = buildScreen(&buf, "H", 3, 0, 80, src, 0);
    const out = buf[0..n];

    // Footer must appear: move to row6col1 then the hint, near the end.
    const move = [_]u8{ ESC, '[', '6', ';', '1', 'H' };
    const want = move ++ hint.*;
    try t.expectEqualSlices(u8, &want, out[n - want.len ..]);
}

test "render.empty_state" {
    const t = std.testing;
    var buf: [4096]u8 = undefined;
    var f = Fixture{};

    const n = buildScreen(&buf, "H", 0, 0, 80, f.singleSource(), 0);
    const out = buf[0..n];

    // `(no claude panes)` at row3col3.
    const move33 = [_]u8{ ESC, '[', '3', ';', '3', 'H' };
    const empty_block = move33 ++ msg_empty.*;
    const idx = std.mem.indexOf(u8, out, &empty_block) orelse return error.NoEmptyState;
    _ = idx;

    // Footer at row4col1 when empty.
    const move41 = [_]u8{ ESC, '[', '4', ';', '1', 'H' };
    const footer_block = move41 ++ hint.*;
    try t.expectEqualSlices(u8, &footer_block, out[n - footer_block.len ..]);
}
