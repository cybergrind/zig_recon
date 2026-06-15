//! layout.zig — the frozen data contract for zig_recon (PLAN.md §2.2 LAYER 0).
//!
//! Every constant here is transcribed verbatim from the FASM oracle under
//! `/mnt/extra/1000/devel/github/fast_recon/src/`, cited per group below. This
//! is the single file all later tracks depend on; the FIELD MEANINGS (not just
//! the numeric offsets) are the contract. Do not change a value without
//! re-checking the cited source line.
//!
//! Offsets are byte offsets into fixed-size records that mirror the FASM
//! arena/cache/row layouts. Records are accessed through these offsets exactly
//! as the FASM refresh/render code does, so a Zig field reorder that preserves
//! Zig semantics but breaks these offsets would still break parity with any
//! code (here or in the oracle) that assumes them.

// ── Lifecycle / event-loop constants (src/fast_recon.asm:13-34) ──────────────

/// Full refresh cadence, milliseconds (fast_recon.asm:15).
pub const REFRESH_MS: u64 = 200;
/// Key-poll slice within a refresh tick, milliseconds (fast_recon.asm:16).
pub const KEY_TICK_MS: u64 = 100;
/// Maximum claude panes tracked per tick; all working buffers are sized to
/// this fixed cap — no dynamic allocation (fast_recon.asm:14).
pub const MAX_PANES: usize = 64;
/// read_file_tail window: at most this many bytes are mmap'd from the END of
/// each session JSONL; long sessions are tens/hundreds of MB and a single
/// tool-result line can be megabytes (fast_recon.asm:24).
pub const JSONL_TAIL_BYTES: usize = 1048576;
/// tmux list-panes capture buffer (fast_recon.asm:13).
pub const OUT_BUF_BYTES: usize = 65536;
/// tmux capture-pane buffer for status classification (_data.inc:166,
/// status.inc:255).
pub const CPS_OUT_BYTES: usize = 16384;
/// Sum of the fixed visible column widths; the highlight/padding math depends
/// on it (fast_recon.asm:34).
pub const ROW_VISIBLE_COLS: usize = 4 + 17 + 25 + 11 + 13 + 15 + 12;

// ── Kill grace timings (src/fast_recon.asm:29-31) ────────────────────────────

/// Poll interval while waiting for a SIGTERM'd pid to exit, milliseconds.
pub const KILL_GRACE_MS: u64 = 100;
/// Number of KILL_GRACE_MS polls before escalating to SIGKILL.
pub const KILL_GRACE_TICKS: u32 = 5;
/// Sleep after SIGKILL to let the kernel reap before refreshing, milliseconds.
pub const KILL_REAP_MS: u64 = 100;

// ── Pane record (tmux list-panes parse output) — src/app/panes.inc:8-15 ───────
//
// One PANE_REC_BYTES record per claude pane. PTR/LEN pairs point into the live
// tmux output buffer (not owned). Set by parse_claude_panes, read everywhere.

pub const PANE_REC_BYTES: usize = 56;
/// q — pointer to session_name bytes inside the tmux output buffer.
pub const PANE_OFF_NAME_PTR: usize = 0;
/// q — length of session_name.
pub const PANE_OFF_NAME_LEN: usize = 8;
/// q — pane_pid parsed from field 3 (the tmux-side pid, pre-descend).
pub const PANE_OFF_PID: usize = 16;
/// q — pointer to pane_current_command bytes (always the 6 bytes "claude").
pub const PANE_OFF_CMD_PTR: usize = 24;
/// q — length of command (always 6; only "claude" rows are kept).
pub const PANE_OFF_CMD_LEN: usize = 32;
/// q — pointer to pane_id bytes ("%N").
pub const PANE_OFF_PANE_ID_PTR: usize = 40;
/// q — length of pane_id.
pub const PANE_OFF_PANE_ID_LEN: usize = 48;

// ── Enriched per-row record (row_data slot) — src/app/row_layout.inc:7-13 ─────
//
// One ROW_BYTES record per displayed pane, populated by refresh and read by
// render through these same offsets.

/// 256 bytes of cwd, NUL-terminated within.
pub const ROW_OFF_CWD: usize = 0;
/// q — length of cwd.
pub const ROW_OFF_CWD_LEN: usize = 256;
/// 128 bytes of jsonl_info (see INFO_* below).
pub const ROW_OFF_INFO: usize = 264;
/// q — pane status code (STATUS_* below).
pub const ROW_OFF_STATUS: usize = 392;
/// 256 bytes of git_info (mirrors PCACHE git layout).
pub const ROW_OFF_GIT: usize = 400;
/// q — epoch seconds parsed from INFO ts_buf; the sort key (descending).
pub const ROW_OFF_TS_EPOCH: usize = 656;
pub const ROW_BYTES: usize = 664;

// ── jsonl_info (model/tokens/timestamp) — src/app/jsonl_parse.inc:14-20 ───────
//
// 128-byte struct embedded at ROW_OFF_INFO. input is the SUM of input_tokens +
// cache_creation_input_tokens + cache_read_input_tokens.

/// q — length of the model string in model_buf (0 ⇒ absent).
pub const INFO_OFF_MODEL_LEN: usize = 0;
/// q — summed input tokens.
pub const INFO_OFF_INPUT: usize = 8;
/// q — output tokens.
pub const INFO_OFF_OUTPUT: usize = 16;
/// q — length of the timestamp string in ts_buf (0 ⇒ absent; also gates the
/// Context column render, fast_recon.asm:1004-1007).
pub const INFO_OFF_TS_LEN: usize = 24;
/// model_buf[64] — raw model id from the JSONL (≤64 bytes).
pub const INFO_OFF_MODEL_BUF: usize = 32;
/// ts_buf[32] — ISO-8601 timestamp string (≤32 bytes).
pub const INFO_OFF_TS_BUF: usize = 96;
pub const INFO_BYTES: usize = 128;

// ── Per-pid stable-fields cache slot — src/app/cache_layout.inc:11-19 ─────────
//
// Caches the expensive-to-recompute identity (cwd, git_info, JSONL sessionId,
// JSONL path). Status/JSONL contents/timestamps are NOT cached.

/// q — owning pid; 0 marks a free slot.
pub const PCACHE_OFF_PID: usize = 0;
/// q — length of cwd.
pub const PCACHE_OFF_CWD_LEN: usize = 8;
/// 256 — cwd, NUL-terminated within.
pub const PCACHE_OFF_CWD: usize = 16;
/// 256 — git_info, mirrors ROW_OFF_GIT layout.
pub const PCACHE_OFF_GIT: usize = 272;
/// q — length of the JSONL session UUID.
pub const PCACHE_OFF_UUID_LEN: usize = 528;
/// 64 — JSONL session UUID.
pub const PCACHE_OFF_UUID: usize = 536;
/// q — length of the absolute JSONL path.
pub const PCACHE_OFF_JPATH_LEN: usize = 600;
/// 1024 — absolute JSONL path.
pub const PCACHE_OFF_JPATH: usize = 608;
pub const PCACHE_BYTES: usize = 1632;

// ── Column widths & header layout — src/app/header.inc:7-22 ───────────────────
//
// Right-pad widths emitted by draw_row; labels land directly above their data
// cells. COL_*_OFF are the running offsets of each field within a header line.

pub const COL_NUM_W: usize = 4;
pub const COL_SESSION_W: usize = 17;
pub const COL_PROJECT_W: usize = 25;
pub const COL_STATUS_W: usize = 11;
pub const COL_MODEL_W: usize = 13;
pub const COL_CONTEXT_W: usize = 15;
pub const COL_LAST_W: usize = 12;

pub const COL_NUM_OFF: usize = 0;
pub const COL_SESSION_OFF: usize = COL_NUM_OFF + COL_NUM_W;
pub const COL_PROJECT_OFF: usize = COL_SESSION_OFF + COL_SESSION_W;
pub const COL_STATUS_OFF: usize = COL_PROJECT_OFF + COL_PROJECT_W;
pub const COL_MODEL_OFF: usize = COL_STATUS_OFF + COL_STATUS_W;
pub const COL_CONTEXT_OFF: usize = COL_MODEL_OFF + COL_MODEL_W;
pub const COL_LAST_OFF: usize = COL_CONTEXT_OFF + COL_CONTEXT_W;
pub const COL_TOTAL_W: usize = COL_LAST_OFF + COL_LAST_W;

pub const HDR_BUF_CAP: usize = 128;

// ── Status codes — src/app/status.inc:11-14 ──────────────────────────────────
//
// New (0) is PHANTOM in the live flow (PLAN.md §3.4): rows are memset to 0
// then unconditionally overwritten by status_with_hold, which only yields
// Working/Input/Idle. Kept here for byte-parity with the FASM table.

pub const STATUS_NEW: u64 = 0;
pub const STATUS_WORKING: u64 = 1;
pub const STATUS_INPUT: u64 = 2;
pub const STATUS_IDLE: u64 = 3;

// ── Status-hold debounce table — src/app/status_hold.inc:11-12 ────────────────

/// Report Working for this many seconds after the last raw-Working sighting,
/// debouncing spinner-line flicker.
pub const HOLD_SECS: u64 = 30;
/// Linear-probe table size (pid 0 = empty slot; evict oldest when full).
pub const HOLD_ENTRIES: usize = 64;

// ── mtime reconciliation bands — src/app/reconcile.inc:23-24 ──────────────────

/// age ≤ FRESH_SECS ⇒ force WORKING and bump ts_epoch up to mtime.
pub const FRESH_SECS: u64 = 30;
/// age > STALE_SECS ⇒ flip WORKING → IDLE (middle band trusts the spinner).
pub const STALE_SECS: u64 = 1800;

// ── /proc/{pid}/stat start-time math — src/os/proc_paths.inc:59-61 ────────────

/// Kernel CONFIG_HZ_100: starttime jiffies → seconds divisor.
pub const PID_STAT_HZ: u64 = 100;
/// /proc/{pid}/stat read buffer.
pub const PID_STAT_BUF_BYTES: usize = 1024;
/// /proc/stat read buffer (for btime).
pub const PROC_STAT_BUF_BYTES: usize = 16384;

// ── kernel struct termios (x86_64) — src/common.inc:61-72 ─────────────────────
//
// 4×u32 flags + c_line + c_cc[NCCS=19] = 36 bytes. TCGETS/TCSETS ioctls use
// this kernel layout (not the larger glibc userspace view).

pub const TERMIOS_BYTES: usize = 36;
pub const TIO_OFF_IFLAG: usize = 0;
pub const TIO_OFF_OFLAG: usize = 4;
pub const TIO_OFF_CFLAG: usize = 8;
pub const TIO_OFF_LFLAG: usize = 12;
pub const TIO_OFF_LINE: usize = 16;
pub const TIO_OFF_CC: usize = 17;
pub const TIO_VMIN_IDX: usize = 6;
pub const TIO_VTIME_IDX: usize = 5;
