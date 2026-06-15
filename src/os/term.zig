//! term.zig — terminal control over raw syscalls (PLAN.md §2.2 LAYER 1).
//!
//! Port target: the FASM oracle `src/os/term.inc` (raw termios, ANSI emit,
//! term_get_cols, read_key, sleep). Built on the LAYER-0 `os/sys.zig`
//! raw-syscall wrappers; the LAYER-0 `layout.zig` contract supplies the
//! kernel `struct termios` byte/offset constants (TERMIOS_BYTES, TIO_*).
//!
//! Layer-1: depends only on LAYER-0 `os/sys.zig` + `layout.zig` (and std).
//!
//! Citations: term.inc:18-39 (sleepMs), :49-103 (termEnterRaw), :105-110
//! (termRestore), :112-185 (termWriteStr + ANSI emitters, bytes from
//! _data.inc:185-206), :187-203 (termGetCols), :234-277 (readKey).

const std = @import("std");
const sys = @import("sys.zig");
const layout = @import("../layout.zig");
const linux = std.os.linux;

// Dependency anchor: pin the LAYER-0 layout contract this module builds on.
comptime {
    std.debug.assert(layout.MAX_PANES > 0);
    std.debug.assert(layout.TERMIOS_BYTES == 36);
}

// ── ioctl / poll constants (re-exported from std.os.linux) ──────────────────

const TCGETS: u32 = linux.T.CGETS;
const TCSETS: u32 = linux.T.CSETS;
const TIOCGWINSZ: u32 = linux.T.IOCGWINSZ;
const POLLIN: i16 = linux.POLL.IN;

// ── kernel termios flag bits (x86_64) — common.inc:44-59 ────────────────────
// Input flags
const T_BRKINT: u32 = 0x0002;
const T_ICRNL: u32 = 0x0100;
const T_INPCK: u32 = 0x0010;
const T_ISTRIP: u32 = 0x0020;
const T_IXON: u32 = 0x0400;
// Output flags
const T_OPOST: u32 = 0x0001;
// Control flags
const T_CSIZE: u32 = 0x0030;
const T_PARENB: u32 = 0x0100;
const T_CS8: u32 = 0x0030;
// Local flags
const T_ECHO: u32 = 0x0008;
const T_ICANON: u32 = 0x0002;
const T_IEXTEN: u32 = 0x8000;
const T_ISIG: u32 = 0x0001;

// ── sleepMs (term.inc:18-39) ────────────────────────────────────────────────

/// Decompose milliseconds into a (tv_sec, tv_nsec) timespec pair.
///   tv_sec  = ms / 1000
///   tv_nsec = (ms % 1000) * 1_000_000
/// Pure helper, factored out so the decomposition can be asserted without a
/// real sleep (mirrors the div/imul block at term.inc:23-30).
pub fn msToTimespec(ms: u64) sys.timespec {
    return .{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * 1_000_000),
    };
}

/// Sleep the calling thread for `ms` milliseconds. `ms == 0` is a no-op
/// (term.inc:19-20). Returns 0 on success or -errno.
pub fn sleepMs(ms: u64) isize {
    if (ms == 0) return 0;
    const req = msToTimespec(ms);
    return sys.nanosleep(&req, null);
}

// ── termEnterRaw / termRestore (term.inc:49-110) ────────────────────────────

/// A kernel `struct termios` snapshot buffer: TERMIOS_BYTES of opaque bytes the
/// caller owns, read/written through the layout.TIO_* offsets (mirrors the
/// FASM save_buf / _term_raw_buf scratch).
pub const Termios = [layout.TERMIOS_BYTES]u8;

inline fn tioGetFlag(buf: *const Termios, off: usize) u32 {
    return std.mem.readInt(u32, buf[off..][0..4], .little);
}
inline fn tioSetFlag(buf: *Termios, off: usize, v: u32) void {
    std.mem.writeInt(u32, buf[off..][0..4], v, .little);
}

/// Snapshot the current termios of `fd` into `save`, then put `fd` into raw
/// mode (term.inc:49-103). `save` stays pristine for termRestore; the raw
/// config is built in a local copy. Returns 0 on success or -errno.
pub fn termEnterRaw(fd: sys.fd_t, save: *Termios) isize {
    // TCGETS into save.
    const rc = sys.ioctl(fd, TCGETS, @intFromPtr(save));
    if (rc < 0) return rc;

    // Copy save -> working buffer; modify the working copy only.
    var raw: Termios = save.*;

    // iflag: clear BRKINT|ICRNL|INPCK|ISTRIP|IXON.
    var v = tioGetFlag(&raw, layout.TIO_OFF_IFLAG);
    v &= ~(T_BRKINT | T_ICRNL | T_INPCK | T_ISTRIP | T_IXON);
    tioSetFlag(&raw, layout.TIO_OFF_IFLAG, v);

    // oflag: clear OPOST.
    v = tioGetFlag(&raw, layout.TIO_OFF_OFLAG);
    v &= ~T_OPOST;
    tioSetFlag(&raw, layout.TIO_OFF_OFLAG, v);

    // cflag: clear CSIZE|PARENB, set CS8.
    v = tioGetFlag(&raw, layout.TIO_OFF_CFLAG);
    v &= ~(T_CSIZE | T_PARENB);
    v |= T_CS8;
    tioSetFlag(&raw, layout.TIO_OFF_CFLAG, v);

    // lflag: clear ECHO|ICANON|IEXTEN|ISIG.
    v = tioGetFlag(&raw, layout.TIO_OFF_LFLAG);
    v &= ~(T_ECHO | T_ICANON | T_IEXTEN | T_ISIG);
    tioSetFlag(&raw, layout.TIO_OFF_LFLAG, v);

    // VMIN=0, VTIME=0 — non-blocking single-byte reads (poll governs waiting).
    raw[layout.TIO_OFF_CC + layout.TIO_VMIN_IDX] = 0;
    raw[layout.TIO_OFF_CC + layout.TIO_VTIME_IDX] = 0;

    // TCSETS the raw config.
    return sys.ioctl(fd, TCSETS, @intFromPtr(&raw));
}

/// Restore a previously-saved termios onto `fd` (term.inc:105-110). Returns the
/// raw ioctl result.
pub fn termRestore(fd: sys.fd_t, save: *const Termios) isize {
    return sys.ioctl(fd, TCSETS, @intFromPtr(save));
}

// ── termWriteStr + ANSI emitters (term.inc:112-185) ─────────────────────────
//
// Exact escape bytes from _data.inc:185-206. ESC = 0x1B.

const ESC = 0x1B;

pub const esc_clear = [_]u8{ ESC, '[', '2', 'J', ESC, '[', 'H' };
pub const esc_alt_on = [_]u8{ ESC, '[', '?', '1', '0', '4', '9', 'h' };
pub const esc_alt_off = [_]u8{ ESC, '[', '?', '1', '0', '4', '9', 'l' };
pub const esc_cursor_hide = [_]u8{ ESC, '[', '?', '2', '5', 'l' };
pub const esc_cursor_show = [_]u8{ ESC, '[', '?', '2', '5', 'h' };
pub const esc_inverse = [_]u8{ ESC, '[', '7', 'm' };
pub const esc_reset = [_]u8{ ESC, '[', '0', 'm' };
pub const esc_sel_bg_on = [_]u8{ ESC, '[', '4', '8', ';', '5', ';', '2', '3', '8', 'm' };
pub const esc_sel_bg_off = [_]u8{ ESC, '[', '4', '9', 'm' };
pub const esc_fg_turquoise = [_]u8{ ESC, '[', '3', '8', ';', '5', ';', '5', '1', 'm' };
pub const esc_fg_default = [_]u8{ ESC, '[', '3', '9', 'm' };

/// Write a byte-string to stdout (fd 1), as term_write_str (term.inc:112-119).
/// Returns the raw write result.
pub fn termWriteStr(s: []const u8) isize {
    return sys.write(1, s.ptr, s.len);
}

pub fn termClear() isize {
    return termWriteStr(&esc_clear);
}
pub fn termAltOn() isize {
    return termWriteStr(&esc_alt_on);
}
pub fn termAltOff() isize {
    return termWriteStr(&esc_alt_off);
}
pub fn termCursorHide() isize {
    return termWriteStr(&esc_cursor_hide);
}
pub fn termCursorShow() isize {
    return termWriteStr(&esc_cursor_show);
}
pub fn termInverse() isize {
    return termWriteStr(&esc_inverse);
}
pub fn termReset() isize {
    return termWriteStr(&esc_reset);
}
pub fn termSelectBgOn() isize {
    return termWriteStr(&esc_sel_bg_on);
}
pub fn termSelectBgOff() isize {
    return termWriteStr(&esc_sel_bg_off);
}
pub fn termFgTurquoise() isize {
    return termWriteStr(&esc_fg_turquoise);
}
pub fn termFgDefault() isize {
    return termWriteStr(&esc_fg_default);
}

// ── termGetCols (term.inc:187-203) ──────────────────────────────────────────

/// Query the terminal column count via TIOCGWINSZ on stdout (fd 1). The kernel
/// `struct winsize` is { u16 row, col, xpixel, ypixel }; col is at offset 2.
/// Falls back to 80 on ioctl failure or a zero column count.
pub fn termGetCols() u32 {
    // struct winsize: 4×u16 = 8 bytes.
    var ws: [8]u8 = undefined;
    const rc = sys.ioctl(1, TIOCGWINSZ, @intFromPtr(&ws));
    if (rc < 0) return 80;
    const col = std.mem.readInt(u16, ws[2..4], .little);
    if (col == 0) return 80;
    return col;
}

// ── readKey (term.inc:234-277) ──────────────────────────────────────────────

/// Wait up to `timeout_ms` for a byte on `fd` via poll(POLLIN), then read one
/// byte. Returns the byte value (0..255), or -1 on timeout / EOF / error
/// (term.inc:234-277).
pub fn readKey(fd: sys.fd_t, timeout_ms: i32) isize {
    var pfd = [_]sys.pollfd{.{ .fd = fd, .events = POLLIN, .revents = 0 }};
    const pr = sys.poll(&pfd, 1, timeout_ms);
    if (pr <= 0) return -1;
    if ((pfd[0].revents & POLLIN) == 0) return -1;

    var byte: [1]u8 = undefined;
    const n = sys.read(fd, &byte, 1);
    if (n != 1) return -1;
    return byte[0];
}

// ── tests ────────────────────────────────────────────────────────────────────

test "term.io" {
    const t = std.testing;

    // sleepMs(0) is a no-op and returns ok; sleepMs(1) does a small sleep.
    try t.expect(sleepMs(0) == 0);
    try t.expect(sleepMs(1) == 0);

    // nanosleep tv_sec/tv_nsec decomposition for a sample ms.
    const ts = msToTimespec(2500);
    try t.expect(ts.sec == 2);
    try t.expect(ts.nsec == 500_000_000);
    const ts0 = msToTimespec(0);
    try t.expect(ts0.sec == 0 and ts0.nsec == 0);
    const ts999 = msToTimespec(999);
    try t.expect(ts999.sec == 0 and ts999.nsec == 999_000_000);

    // ANSI escape byte-strings are exactly correct (leading 0x1B included).
    try t.expectEqualSlices(u8, &[_]u8{ 0x1B, '[', '2', 'J', 0x1B, '[', 'H' }, &esc_clear);
    try t.expectEqualSlices(u8, &[_]u8{ 0x1B, '[', '?', '1', '0', '4', '9', 'h' }, &esc_alt_on);
    try t.expectEqualSlices(u8, &[_]u8{ 0x1B, '[', '?', '1', '0', '4', '9', 'l' }, &esc_alt_off);
    try t.expectEqualSlices(u8, &[_]u8{ 0x1B, '[', '?', '2', '5', 'l' }, &esc_cursor_hide);
    try t.expectEqualSlices(u8, &[_]u8{ 0x1B, '[', '?', '2', '5', 'h' }, &esc_cursor_show);
    try t.expectEqualSlices(u8, &[_]u8{ 0x1B, '[', '4', '8', ';', '5', ';', '2', '3', '8', 'm' }, &esc_sel_bg_on);
    try t.expectEqualSlices(u8, &[_]u8{ 0x1B, '[', '4', '9', 'm' }, &esc_sel_bg_off);
    try t.expectEqualSlices(u8, &[_]u8{ 0x1B, '[', '3', '8', ';', '5', ';', '5', '1', 'm' }, &esc_fg_turquoise);
    try t.expectEqualSlices(u8, &[_]u8{ 0x1B, '[', '3', '9', 'm' }, &esc_fg_default);

    // readKey against a pipe: no data + small timeout ⇒ -1; after writing one
    // byte, readKey returns that byte value. Needs no TTY.
    var fds: [2]i32 = undefined;
    try t.expect(sys.pipe(&fds) == 0);
    defer _ = sys.close(fds[0]);
    defer _ = sys.close(fds[1]);

    // Empty pipe, short timeout: poll times out ⇒ -1.
    try t.expect(readKey(fds[0], 10) == -1);

    // Write one byte, then readKey returns exactly that byte.
    const payload = [_]u8{0x41}; // 'A'
    try t.expect(sys.write(fds[1], &payload, 1) == 1);
    try t.expect(readKey(fds[0], 100) == 0x41);

    // Drained again: another read times out ⇒ -1.
    try t.expect(readKey(fds[0], 10) == -1);
}
