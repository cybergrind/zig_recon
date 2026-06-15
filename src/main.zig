//! main.zig — zig_recon entry point and live event loop (PLAN.md §2.2 LAYER M).
//!
//! Phase 4 integration: this wires the render module and every leaf module into
//! the live TUI. It is a faithful port of the FASM oracle `entry` /
//! `refresh_panes` / `redraw` / `draw_row` / kill-grace
//! (`/mnt/extra/1000/devel/github/fast_recon/src/fast_recon.asm:41-641`), but
//! the byte-emitting render path is delegated entirely to `app/render.zig`
//! (render owns the bytes — main never re-implements column layout).
//!
//! Data ownership mirrors the FASM arena invariant (HANDOFF.md:179-191):
//! `refreshPanes` is the single state-mutation point. The big working buffers
//! live in `os/arena.zig`'s `.bss` global; the per-pid stable cache lives in a
//! `pane_cache.Cache` global; the per-tick pane records / sort order / claimed
//! stems live in small `.bss` globals below.

const std = @import("std");
const linux = std.os.linux;

pub const layout = @import("layout.zig");
pub const str = @import("core/str.zig");
pub const num = @import("core/num.zig");
pub const json = @import("core/json.zig");
pub const sort = @import("core/sort.zig");
pub const sys = @import("os/sys.zig");
pub const io = @import("os/io.zig");
pub const proc = @import("os/proc.zig");
pub const term = @import("os/term.zig");
pub const arena = @import("os/arena.zig");
pub const header = @import("app/header.zig");
// Phase 3 — L2+L3 domain tracks.
pub const panes = @import("app/panes.zig");
pub const model = @import("app/model.zig");
pub const timefmt = @import("app/timefmt.zig");
pub const format_tokens = @import("app/format_tokens.zig");
pub const reconcile = @import("app/reconcile.zig");
pub const pane_cache = @import("app/pane_cache.zig");
pub const order = @import("app/order.zig");
pub const procpaths = @import("os/procpaths.zig");
pub const env = @import("os/env.zig");
pub const status_hold = @import("app/status_hold.zig");
pub const status = @import("app/status.zig");
pub const jsonl_first_ts = @import("app/jsonl_first_ts.zig");
pub const jsonl_locate = @import("app/jsonl_locate.zig");
pub const jsonl_in_cwd = @import("app/jsonl_in_cwd.zig");
pub const jsonl_parse = @import("app/jsonl_parse.zig");
pub const sessions = @import("app/sessions.zig");
pub const git_info = @import("app/git_info.zig");
// Phase 4 — RENDER layer (pure buffer builder, byte-assertable).
pub const render = @import("app/render.zig");

/// Custom panic handler (PLAN.md §2.1, MANDATORY). The default handler links
/// std.fmt formatting and stack unwinding, which are a primary size driver and
/// pull in machinery we never want in a freestanding-style binary. We lower
/// every panic to a bare `exit(134)` (128 + SIGABRT) with no formatting.
pub const panic = std.debug.FullPanic(struct {
    fn handle(_: []const u8, _: ?usize) noreturn {
        linux.exit(134);
    }
}.handle);

// ── git_info byte layout (git_info.inc:14-20) ────────────────────────────────
// The git_info sub-record packed into the 256-byte cache/row git span. Render
// reads these same offsets (render.zig GIT_OFF_*).
const GIT_OFF_REPO_LEN: usize = 0;
const GIT_OFF_DIR_LEN: usize = 8;
const GIT_OFF_BR_LEN: usize = 16;
const GIT_OFF_REPO_BUF: usize = 24;
const GIT_OFF_DIR_BUF: usize = 88;
const GIT_OFF_BR_BUF: usize = 216;

const PANE_REC_BYTES = layout.PANE_REC_BYTES;
const MAX_PANES = layout.MAX_PANES;

// ── live UI state (.bss; mirrors fast_recon.asm:1122-1139 bookkeeping) ───────

/// Raw PANE_REC_BYTES records (render's paneRec source). The name/pane_id
/// PTR/LEN fields point INTO `arena.g.out_buf`, so the tmux capture must stay
/// resident until the redraw that consumes it (it does — one refresh/redraw
/// pair per tick).
var pane_recs: [MAX_PANES * PANE_REC_BYTES]u8 = undefined;
/// Display→real index permutation (sort_order), filled by computePaneOrder.
var sort_order: [MAX_PANES]u32 = undefined;
/// Scratch keys for the descending sort (order.zig contract).
var sort_keys: [MAX_PANES]u64 = undefined;
/// alive_pids fed to Cache.evictMissing (i32, the FASM alive set type).
var alive_pids: [MAX_PANES]i32 = undefined;
/// Claimed JSONL stems (claimed-UUID exclusion set, fast_recon.asm:193-252).
var claimed: [MAX_PANES][jsonl_in_cwd.CLAIM_SLOT]u8 = undefined;
var claimed_n: usize = 0;

/// The per-pid stable-fields cache (pane_cache). One owner, like the arena.
var cache: pane_cache.Cache = undefined;

/// Output buffer for one assembled screen (render.buildScreen target). Sized
/// generously: header + MAX_PANES rows of ANSI-decorated cells + the 256-byte
/// full-width selection pad each. OUT_BUF_BYTES (64 KB) comfortably bounds it.
var screen_buf: [layout.OUT_BUF_BYTES]u8 = undefined;

var n_panes: usize = 0;
var sel: usize = 0;
var term_cols: u32 = 80;
var now_secs: i64 = 0;
var header_len: usize = 0;

// ── raw pane-record field helpers ────────────────────────────────────────────

inline fn paneRec(i: usize) []u8 {
    return pane_recs[i * PANE_REC_BYTES ..][0..PANE_REC_BYTES];
}
inline fn setQ(rec: []u8, off: usize, v: u64) void {
    std.mem.writeInt(u64, rec[off..][0..8], v, .little);
}
inline fn getQ(rec: []const u8, off: usize) u64 {
    return std.mem.readInt(u64, rec[off..][0..8], .little);
}

/// Write a parsed `panes.Pane` into raw record `i` (the PTR/LEN pairs point into
/// the still-resident tmux capture buffer).
fn storePane(i: usize, p: panes.Pane) void {
    const rec = paneRec(i);
    setQ(rec, layout.PANE_OFF_NAME_PTR, @intFromPtr(p.name.ptr));
    setQ(rec, layout.PANE_OFF_NAME_LEN, p.name.len);
    setQ(rec, layout.PANE_OFF_PID, p.pid);
    setQ(rec, layout.PANE_OFF_CMD_PTR, @intFromPtr(p.cmd.ptr));
    setQ(rec, layout.PANE_OFF_CMD_LEN, p.cmd.len);
    setQ(rec, layout.PANE_OFF_PANE_ID_PTR, @intFromPtr(p.pane_id.ptr));
    setQ(rec, layout.PANE_OFF_PANE_ID_LEN, p.pane_id.len);
}

inline fn panePid(i: usize) u64 {
    return getQ(paneRec(i), layout.PANE_OFF_PID);
}
inline fn paneIdSlice(i: usize) []const u8 {
    const rec = paneRec(i);
    const ptr = getQ(rec, layout.PANE_OFF_PANE_ID_PTR);
    const len = getQ(rec, layout.PANE_OFF_PANE_ID_LEN);
    if (ptr == 0 or len == 0) return &[_]u8{};
    return @as([*]const u8, @ptrFromInt(ptr))[0..len];
}

// ── tmux list-panes argv (fast_recon.asm:1081-1086, §3.8) ────────────────────

const path_tmux: [*:0]const u8 = "/usr/bin/tmux";
const arg_lp: [*:0]const u8 = "list-panes";
const arg_a: [*:0]const u8 = "-a";
const arg_F: [*:0]const u8 = "-F";
const arg_fmt: [*:0]const u8 = "#{pane_id}|#{session_name}|#{pane_pid}|#{pane_current_command}";
const argv_tmux = [_:null]?[*:0]const u8{ path_tmux, arg_lp, arg_a, arg_F, arg_fmt };

// ── claim_jsonl_path (fast_recon.asm:193-252) ────────────────────────────────

/// Record the stem (basename minus ".jsonl") of `jpath` into the claimed set so
/// the next pane's fallback lookup skips this file. Bounded by MAX_PANES slots.
fn claimJsonlPath(jpath: []const u8) void {
    if (claimed_n >= MAX_PANES) return;
    if (jpath.len < ".jsonl".len) return;

    // stem = [last '/'+1, len-6). No slash ⇒ nothing to claim.
    var slash: usize = jpath.len;
    var k: usize = jpath.len;
    while (k > 0) : (k -= 1) {
        if (jpath[k - 1] == '/') {
            slash = k;
            break;
        }
    }
    if (slash == jpath.len) return; // no slash found
    const stem_end = jpath.len - ".jsonl".len;
    if (stem_end <= slash) return; // empty stem
    const stem = jpath[slash..stem_end];

    const slot = &claimed[claimed_n];
    @memset(slot, 0);
    const n = @min(stem.len, jsonl_in_cwd.CLAIM_SLOT - 1);
    @memcpy(slot[0..n], stem[0..n]);
    claimed_n += 1;
}

// ── git_info → 256-byte git span (git_info.inc layout) ───────────────────────

/// Pack a resolved `git_info.GitInfo` into the 256-byte git span `dst` at the
/// GIT_OFF_* offsets render reads.
fn writeGitSpan(dst: []u8, gi: git_info.GitInfo) void {
    @memset(dst[0..256], 0);
    const repo = gi.repoName();
    const dir = gi.relativeDir();
    const br = gi.branch();
    setQ(dst, GIT_OFF_REPO_LEN, repo.len);
    setQ(dst, GIT_OFF_DIR_LEN, dir.len);
    setQ(dst, GIT_OFF_BR_LEN, br.len);
    @memcpy(dst[GIT_OFF_REPO_BUF..][0..repo.len], repo);
    @memcpy(dst[GIT_OFF_DIR_BUF..][0..dir.len], dir);
    @memcpy(dst[GIT_OFF_BR_BUF..][0..br.len], br);
}

// ── refreshPanes (fast_recon.asm:258-641, PLAN §3.2) ─────────────────────────

/// The single state-mutation point: shell tmux, parse claude rows, descend each
/// pane_pid to its claude child, then enrich every row (status / cwd / git /
/// JSONL resolve+parse / reconcile) and compute the descending display order.
fn refreshPanes() void {
    // Cache "now" for status-debounce + relative-time formatting (asm:264-266).
    now_secs = timefmt.nowEpochSecs();

    // exec tmux list-panes into the arena out_buf (asm:268-275).
    const out = arena.g.outBuf();
    const r = proc.execCapture(path_tmux, &argv_tmux, out);
    const captured: usize = switch (r) {
        .ok => |o| o.bytes,
        .err => {
            // Empty tmux output ⇒ n_panes=0, sel=0 (asm:634-641).
            n_panes = 0;
            sel = 0;
            return;
        },
    };

    // parse_claude_panes (asm:277-282).
    var parsed: [MAX_PANES]panes.Pane = undefined;
    const np = panes.parseClaudePanes(out[0..captured], &parsed);
    n_panes = np;
    var i: usize = 0;
    while (i < np) : (i += 1) storePane(i, parsed[i]);

    // Descend each pane_pid to the actual claude child (asm:288-307).
    i = 0;
    while (i < np) : (i += 1) {
        const descended = procpaths.pidDescendToClaude(panePid(i));
        setQ(paneRec(i), layout.PANE_OFF_PID, descended);
    }

    // Clamp sel to [0, np) (asm:309-320).
    if (sel >= np) sel = if (np == 0) 0 else np - 1;

    // Reset claimed-stem list (asm:324).
    claimed_n = 0;

    // Build alive_pids[] and evict cache slots for vanished pids (asm:326-343).
    i = 0;
    while (i < np) : (i += 1) alive_pids[i] = @intCast(@as(i64, @bitCast(panePid(i))));
    cache.evictMissing(alive_pids[0..np]);

    // PRE-PASS: claim every cached pane's jsonl_path so cold misses below don't
    // collide with a warm pane not yet visited (asm:345-376).
    i = 0;
    while (i < np) : (i += 1) {
        if (cache.lookup(panePid(i))) |slot| {
            if (slot.jpath_len != 0) claimJsonlPath(slot.jpath[0..slot.jpath_len]);
        }
    }

    // Enrich every row (asm:378-618).
    i = 0;
    while (i < np) : (i += 1) enrichRow(i);

    // Build sort order from per-row ts_epoch (asm:620-626).
    computeOrder(np);
}

/// Enrich row `i`: status + stable identity (cwd/git/uuid/jpath via cache) +
/// per-tick JSONL parse + mtime reconciliation (asm:378-618).
fn enrichRow(i: usize) void {
    const row = arena.g.row(i);
    const pid = panePid(i);

    // Zero the row (asm:396-400); status field ⇒ 0/New, then overwritten below.
    @memset(row, 0);

    // Pane status via tmux capture, then debounce Working↔Idle (asm:402-410).
    const raw = status.classifyPaneStatus(paneIdSlice(i));
    const st = status_hold.statusWithHold(pid, raw, @intCast(now_secs));
    setQ(row, layout.ROW_OFF_STATUS, st);

    // Resolve stable identity via per-pid cache (asm:412-457).
    var slot: *pane_cache.Slot = undefined;
    if (cache.lookup(pid)) |warm| {
        slot = warm;
        // Already-resolved JSONL path ⇒ skip discovery (asm:444-457).
        if (slot.jpath_len == 0) resolveJsonl(slot, pid);
    } else {
        // Cold miss: alloc + populate cwd/git (asm:420-440).
        slot = cache.alloc(pid);
        var cwd_buf: [256]u8 = undefined;
        const cr = procpaths.pidCwd(pid, &cwd_buf);
        if (cr.err < 0) {
            // readlink failed ⇒ unusable slot; mirror nothing (asm:430-432).
            slot.pid = 0;
        } else {
            slot.cwd_len = cr.len;
            @memcpy(slot.cwd[0..cr.len], cwd_buf[0..cr.len]);
            if (cr.len < slot.cwd.len) slot.cwd[cr.len] = 0;
            const gi = git_info.gitProjectInfo(cwd_buf[0..cr.len]);
            writeGitSpan(slot.git[0..], gi);
            resolveJsonl(slot, pid);
        }
    }

    // Mirror cached cwd + git into the per-tick row (asm:508-519).
    @memcpy(row[layout.ROW_OFF_CWD..][0..256], slot.cwd[0..256]);
    setQ(row, layout.ROW_OFF_CWD_LEN, slot.cwd_len);
    @memcpy(row[layout.ROW_OFF_GIT..][0..256], slot.git[0..256]);

    // Re-read the JSONL tail every tick and parse it into ROW_OFF_INFO
    // (asm:521-581).
    if (slot.jpath_len != 0) {
        const jpath: [*:0]const u8 = @ptrCast(&slot.jpath);
        const tail = io.readFileTail(jpath, layout.JSONL_TAIL_BYTES);
        if (!tail.failed() and tail.len != 0 and @intFromPtr(tail.ptr) > 1) {
            var bytes = tail.bytes();
            // If mmap started mid-file, skip the (likely partial) first line
            // (asm:537-561).
            if (tail.offset != 0) {
                var nl: usize = 0;
                while (nl < bytes.len and bytes[nl] != '\n') nl += 1;
                bytes = if (nl < bytes.len) bytes[nl + 1 ..] else bytes[bytes.len..];
            }
            if (bytes.len != 0) {
                var info: jsonl_parse.Info = .{};
                jsonl_parse.parseJsonlBuf(bytes, &info);
                @memcpy(row[layout.ROW_OFF_INFO..][0..layout.INFO_BYTES], std.mem.asBytes(&info));
            }
            io.releaseFile(tail.ptr, tail.len);
        }
    }

    // ts_epoch from INFO_OFF_TS_BUF if present (asm:584-595).
    const ts_len = getQ(row[layout.ROW_OFF_INFO..], layout.INFO_OFF_TS_LEN);
    var ts_epoch: u64 = 0;
    if (ts_len != 0) {
        const ts = row[layout.ROW_OFF_INFO + layout.INFO_OFF_TS_BUF ..][0..ts_len];
        ts_epoch = timefmt.iso8601ToEpoch(ts);
    }
    setQ(row, layout.ROW_OFF_TS_EPOCH, ts_epoch);

    // Reconcile Status + ts_epoch against the JSONL mtime (asm:597-614).
    var mtime: i64 = -1;
    if (slot.jpath_len != 0) {
        const jpath: [*:0]const u8 = @ptrCast(&slot.jpath);
        const m = io.pathMtime(jpath);
        if (m >= 0) mtime = m;
    }
    var rrow = reconcile.Row{
        .status = getQ(row, layout.ROW_OFF_STATUS),
        .ts_epoch = getQ(row, layout.ROW_OFF_TS_EPOCH),
    };
    reconcile.reconcileStatusLast(&rrow, mtime, now_secs);
    setQ(row, layout.ROW_OFF_STATUS, rrow.status);
    setQ(row, layout.ROW_OFF_TS_EPOCH, rrow.ts_epoch);
}

/// Resolve a JSONL path into `slot` (asm:459-506): pidSessionId→findJsonlPath,
/// else findJsonlByPidStart (NO mtime-newest fallthrough). On success record the
/// path and claim its stem.
fn resolveJsonl(slot: *pane_cache.Slot, pid: u64) void {
    if (slot.cwd_len == 0) return; // need a cwd (asm:461-462)

    var path_buf: [1024]u8 = undefined;
    var got: ?usize = null;

    // Primary: {pid}.json sessionId → find_jsonl_path (asm:464-477).
    if (sessions.pidSessionId(pid, slot.uuid[0..])) |uuid_len| {
        slot.uuid_len = uuid_len;
        const fr = jsonl_locate.findJsonlPath(slot.uuid[0..uuid_len], &path_buf);
        if (!fr.err) got = fr.len;
    }

    // Fallback: pid-start-anchored search (asm:478-496). Deliberately NO
    // mtime-newest fallthrough — leave fields blank rather than show a wrong
    // pairing.
    if (got == null) {
        const se = procpaths.pidStartEpoch(pid);
        if (se.err == 0) {
            const fr = jsonl_in_cwd.findJsonlByPidStart(
                slot.cwd[0..slot.cwd_len],
                &path_buf,
                @intCast(se.epoch),
            );
            if (!fr.err) got = fr.len;
        }
    }

    if (got) |len| {
        slot.jpath_len = len;
        @memcpy(slot.jpath[0..len], path_buf[0..len]);
        if (len < slot.jpath.len) slot.jpath[len] = 0;
        claimJsonlPath(path_buf[0..len]);
    }
}

/// computeOrder — fill sort_order with the ts-descending display permutation
/// (asm:620-626). Uses a transient Row view over each row's ts_epoch.
fn computeOrder(np: usize) void {
    if (np == 0) return;
    var rows: [MAX_PANES]order.Row = undefined;
    var i: usize = 0;
    while (i < np) : (i += 1) {
        rows[i] = .{ .ts_epoch = getQ(arena.g.row(i), layout.ROW_OFF_TS_EPOCH) };
    }
    order.computePaneOrder(rows[0..np], sort_order[0..np], sort_keys[0..np]);
}

// ── render bridge ────────────────────────────────────────────────────────────

/// RowSource backing for render.buildScreen: maps a DISPLAY index through
/// sort_order to the real row/pane record (mirrors draw_row's sort_order lookup,
/// asm:760-769).
fn srcRowRec(_: *const anyopaque, display_idx: usize) []const u8 {
    return arena.g.row(sort_order[display_idx]);
}
fn srcPaneRec(_: *const anyopaque, display_idx: usize) []const u8 {
    return paneRec(sort_order[display_idx]);
}

/// redraw — assemble the screen via render.buildScreen and write it to fd 1
/// (asm:646-743). render owns the bytes; main only forwards them.
fn redraw() void {
    const src = render.RowSource{
        .rowRec = srcRowRec,
        .paneRec = srcPaneRec,
        .ctx = @ptrFromInt(@alignOf(usize)), // unused; non-null placeholder
    };
    const n = render.buildScreen(
        &screen_buf,
        arena.g.headerBuf()[0..header_len],
        n_panes,
        sel,
        term_cols,
        src,
        now_secs,
    );
    _ = sys.write(1, screen_buf[0..n].ptr, n);
}

// ── kill-escalation FSM (asm:129-169, PLAN §3.1) ─────────────────────────────

/// kill(pid, 0) probe: 0 ⇒ alive, non-zero ⇒ gone (asm:153-157).
inline fn pidAlive(pid: sys.pid_t) bool {
    return sys.kill(pid, @enumFromInt(0)) == 0;
}

/// Kill the selected pane's claude pid: SIGTERM, grace-poll, escalate to
/// SIGKILL, then refresh (asm:129-169). `sel` is a DISPLAY index mapped through
/// sort_order to the real pane record (asm:133-142).
fn keyKill() void {
    if (n_panes == 0) return;
    const real = sort_order[sel];
    const pid: sys.pid_t = @intCast(@as(i64, @bitCast(panePid(real))));

    _ = sys.kill(pid, sys.SIG.TERM);

    // Poll up to KILL_GRACE_TICKS × KILL_GRACE_MS for the pid to exit.
    var ticks: u32 = layout.KILL_GRACE_TICKS;
    var escalate = true;
    while (ticks > 0) : (ticks -= 1) {
        _ = term.sleepMs(layout.KILL_GRACE_MS);
        if (!pidAlive(pid)) {
            escalate = false;
            break;
        }
    }
    if (escalate) {
        _ = sys.kill(pid, sys.SIG.KILL);
        _ = term.sleepMs(layout.KILL_REAP_MS);
    }

    refreshPanes();
    redraw();
}

// ── selection movement (asm:105-127) ─────────────────────────────────────────

fn keyDown() void {
    if (n_panes == 0) return; // no-op when empty (asm:106-108)
    sel = if (sel + 1 < n_panes) sel + 1 else 0; // wrap to 0
    redraw();
}
fn keyUp() void {
    if (n_panes == 0) return; // no-op when empty (asm:116-118)
    sel = if (sel == 0) n_panes - 1 else sel - 1; // wrap to n-1
    redraw();
}

// ── entry / lifecycle (asm:41-191) ────────────────────────────────────────────

pub fn main() void {
    var tsave: term.Termios = undefined;
    var in_raw = false;

    // Startup: cache term width, build header once, enter raw, alt-on, hide
    // cursor, first refresh + redraw (asm:49-70).
    cache.reset();
    status_hold.statusHoldReset();

    term_cols = term.termGetCols();
    header_len = header.buildHeader(arena.g.headerBuf(), layout.HDR_BUF_CAP);

    // Terminal setup ordering: enter_raw → alt_on → cursor_hide (asm:59-67).
    if (term.termEnterRaw(0, &tsave) < 0) {
        linux.exit(2); // terminal-setup failure (asm:188-191)
    }
    in_raw = true;
    _ = term.termAltOn();
    _ = term.termCursorHide();

    refreshPanes();
    redraw();

    // Event loop: drain a REFRESH_MS tick in KEY_TICK_MS poll slices
    // (asm:72-103).
    event: while (true) {
        var remaining: i64 = @intCast(layout.REFRESH_MS);
        while (remaining > 0) {
            const slice: i64 = @min(remaining, @as(i64, @intCast(layout.KEY_TICK_MS)));
            remaining -= slice;

            const key = term.readKey(0, @intCast(slice));
            if (key == -1) continue;

            switch (@as(u8, @intCast(key & 0xFF))) {
                'q', 0x03 => break :event, // q / Ctrl-C → quit
                'j' => keyDown(),
                'k' => keyUp(),
                'x' => keyKill(),
                else => {}, // ignore others (asm:103)
            }
        }
        // Tick drained → full refresh + redraw (asm:171-174).
        refreshPanes();
        redraw();
    }

    // Quit path: cursor show → alt off → restore termios (only if raw was
    // entered) → exit 0 (asm:176-187). Teardown is the reverse of setup.
    _ = term.termCursorShow();
    _ = term.termAltOff();
    if (in_raw) _ = term.termRestore(0, &tsave);
    linux.exit(0);
}

// ── tests ──────────────────────────────────────────────────────────────────

test {
    // Make each module's tests reachable from `zig build test`.
    std.testing.refAllDecls(@import("layout.zig"));
    std.testing.refAllDecls(@import("core/str.zig"));
    std.testing.refAllDecls(@import("core/num.zig"));
    std.testing.refAllDecls(@import("core/json.zig"));
    std.testing.refAllDecls(@import("core/sort.zig"));
    std.testing.refAllDecls(@import("os/sys.zig"));
    std.testing.refAllDecls(@import("os/io.zig"));
    std.testing.refAllDecls(@import("os/proc.zig"));
    std.testing.refAllDecls(@import("os/term.zig"));
    std.testing.refAllDecls(@import("os/arena.zig"));
    std.testing.refAllDecls(@import("app/header.zig"));
    // Phase 3 — L2+L3 domain tracks.
    std.testing.refAllDecls(@import("app/panes.zig"));
    std.testing.refAllDecls(@import("app/model.zig"));
    std.testing.refAllDecls(@import("app/timefmt.zig"));
    std.testing.refAllDecls(@import("app/format_tokens.zig"));
    std.testing.refAllDecls(@import("app/reconcile.zig"));
    std.testing.refAllDecls(@import("app/pane_cache.zig"));
    std.testing.refAllDecls(@import("app/order.zig"));
    std.testing.refAllDecls(@import("os/procpaths.zig"));
    std.testing.refAllDecls(@import("os/env.zig"));
    std.testing.refAllDecls(@import("app/status_hold.zig"));
    std.testing.refAllDecls(@import("app/status.zig"));
    std.testing.refAllDecls(@import("app/jsonl_first_ts.zig"));
    std.testing.refAllDecls(@import("app/jsonl_locate.zig"));
    std.testing.refAllDecls(@import("app/jsonl_in_cwd.zig"));
    std.testing.refAllDecls(@import("app/jsonl_parse.zig"));
    std.testing.refAllDecls(@import("app/sessions.zig"));
    std.testing.refAllDecls(@import("app/git_info.zig"));
    // Phase 4 — RENDER layer.
    std.testing.refAllDecls(@import("app/render.zig"));
}

test "layout contract: derived column offsets and totals" {
    // The render highlight/padding math depends on these derived sums; this
    // pins the transcription against the FASM oracle (header.inc, fast_recon.asm:34).
    try std.testing.expectEqual(@as(usize, 4 + 17 + 25 + 11 + 13 + 15 + 12), layout.COL_TOTAL_W);
    try std.testing.expectEqual(layout.ROW_VISIBLE_COLS, layout.COL_TOTAL_W);
    try std.testing.expectEqual(@as(usize, 4), layout.COL_SESSION_OFF);
    try std.testing.expectEqual(@as(usize, 4 + 17 + 25 + 11 + 13 + 15), layout.COL_LAST_OFF);
}

// main.resolve_live — guarded integration test (port of
// tests/test_resolve_live.asm). Runs the live resolve+parse chain for any
// running claude pid and asserts at least one lands on a JSONL whose tail
// parses into a non-zero model + timestamp. Skips when `~/.claude` is absent
// (no live system to exercise), exactly like the FASM test's no-pid skip.
test "main.resolve_live" {
    var home_buf: [256]u8 = undefined;
    const home = env.homeDir(&home_buf);
    if (!home.found) return error.SkipZigTest;

    // Require a real ~/.claude directory; else this is not a live system.
    var claude_path: [512]u8 = undefined;
    @memcpy(claude_path[0..home.len], home_buf[0..home.len]);
    const suffix = "/.claude\x00";
    @memcpy(claude_path[home.len..][0..suffix.len], suffix);
    const cp: [*:0]const u8 = @ptrCast(&claude_path);
    const dfd = sys.open(cp, .{ .ACCMODE = .RDONLY }, 0);
    if (dfd < 0) return error.SkipZigTest;
    _ = sys.close(@intCast(dfd));

    // Walk /proc for claude pids and try the full resolve chain on each.
    const proc_fd_raw = sys.open("/proc", .{ .ACCMODE = .RDONLY }, 0);
    if (proc_fd_raw < 0) return error.SkipZigTest;
    const proc_fd: sys.fd_t = @intCast(proc_fd_raw);
    defer _ = sys.close(proc_fd);

    var dentbuf: [8192]u8 align(8) = undefined;
    var resolved_any = false;
    var parsed_ok = false;

    scan: while (true) {
        const got = sys.getdents64(proc_fd, &dentbuf, dentbuf.len);
        if (got <= 0) break;
        const size: usize = @intCast(got);
        var cur: usize = 0;
        while (cur < size) {
            const rec = dentbuf[cur..];
            const reclen = std.mem.readInt(u16, rec[16..18], .little);
            cur += reclen;
            if (rec[18] != 4) continue; // DT_DIR
            const c0 = rec[19];
            if (c0 < '0' or c0 > '9') continue; // numeric (pid) dirs only

            var nl: usize = 0;
            while (rec[19 + nl] != 0) nl += 1;
            const pid = num.parseU64(rec[19..][0..nl]).value;
            if (pid == 0) continue;

            // Is this a claude pid? Resolve its sessionId; a non-claude pid has
            // no sessions/{pid}.json.
            var uuid: [64]u8 = undefined;
            const uuid_len = sessions.pidSessionId(pid, &uuid) orelse continue;

            var path_buf: [1024]u8 = undefined;
            const fr = jsonl_locate.findJsonlPath(uuid[0..uuid_len], &path_buf);
            if (fr.err) continue;
            resolved_any = true;

            const jpath: [*:0]const u8 = @ptrCast(&path_buf);
            const tail = io.readFileTail(jpath, 1048576);
            if (tail.failed() or tail.len == 0 or @intFromPtr(tail.ptr) <= 1) continue;
            defer io.releaseFile(tail.ptr, tail.len);

            var bytes = tail.bytes();
            if (tail.offset != 0) {
                if (std.mem.indexOfScalar(u8, bytes, '\n')) |i| {
                    bytes = bytes[i + 1 ..];
                } else continue;
            }

            var info: jsonl_parse.Info = .{};
            jsonl_parse.parseJsonlBuf(bytes, &info);
            if (info.model_len > 0 and info.ts_len > 0) {
                parsed_ok = true;
                break :scan;
            }
        }
    }

    // No claude pid produced a resolvable JSONL ⇒ nothing live to assert (the
    // FASM test exits 0 on the no-pid path). Only when we DID resolve a path do
    // we demand a clean parse.
    if (!resolved_any) return error.SkipZigTest;
    try std.testing.expect(parsed_ok);
}
