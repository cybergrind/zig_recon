//! sys.zig — thin raw-syscall wrappers (PLAN.md §2.2 LAYER 0).
//!
//! Each function is a one-line passthrough to `std.os.linux`, the raw-syscall
//! layer. We deliberately do NOT use std.fs / std.process / std.posix: those
//! wrap every call in Zig error sets and panic/unwind machinery that is a
//! primary binary-size driver (PLAN.md §2.1).
//!
//! Calling convention mirrors the FASM oracle (src/os/sys.inc): every wrapper
//! returns the raw kernel return value as an `isize`. A negative result is
//! `-errno`; callers test the sign rather than translating into an error set
//! (error sets would re-introduce the machinery we are avoiding). The kernel
//! returns at most a 2 GB error band, so the unsigned `u64` from `linux` casts
//! losslessly into `isize` on x86_64.
//!
//! This is LAYER 0: it depends only on the frozen `layout.zig` contract; the
//! io / proc / term tracks in Phase 2 build atop these.

const std = @import("std");
const linux = std.os.linux;

pub const layout = @import("../layout.zig");

// Re-export the kernel structs/enums callers pass through these wrappers, so
// the io/proc/term tracks reference one stable name (sys.timespec, …) instead
// of reaching into std.os.linux themselves.
pub const fd_t = linux.fd_t;
pub const pid_t = linux.pid_t;
pub const mode_t = linux.mode_t;
pub const timespec = linux.timespec;
pub const pollfd = linux.pollfd;
pub const rusage = linux.rusage;
pub const clockid_t = linux.clockid_t;
pub const O = linux.O;
pub const PROT = linux.PROT;
pub const MAP = linux.MAP;
pub const SIG = linux.SIG;

/// Fold a raw kernel `u64` return value into the signed convention used
/// throughout: success is `>= 0`, failure is the negative `-errno`.
inline fn sret(rc: u64) isize {
    return @bitCast(rc);
}

// ── File I/O ──────────────────────────────────────────────────────────────

/// read(fd, buf, count) -> bytes read, 0 at EOF, or -errno.
pub inline fn read(fd: fd_t, buf: [*]u8, count: usize) isize {
    return sret(linux.read(fd, buf, count));
}

/// write(fd, buf, count) -> bytes written or -errno.
pub inline fn write(fd: fd_t, buf: [*]const u8, count: usize) isize {
    return sret(linux.write(fd, buf, count));
}

/// open(path, flags, mode) -> fd or -errno. (`sys_open`, sys.inc:13.)
pub inline fn open(path: [*:0]const u8, flags: O, mode: mode_t) isize {
    return sret(linux.open(path, flags, mode));
}

/// openat(dirfd, path, flags, mode) -> fd or -errno. The modern form; `open`
/// is openat(AT_FDCWD, …) on archs without the legacy number.
pub inline fn openat(dirfd: fd_t, path: [*:0]const u8, flags: O, mode: mode_t) isize {
    return sret(linux.openat(dirfd, path, flags, mode));
}

/// close(fd) -> 0 or -errno.
pub inline fn close(fd: fd_t) isize {
    return sret(linux.close(fd));
}

/// dup2(oldfd, newfd) -> newfd or -errno.
pub inline fn dup2(oldfd: fd_t, newfd: fd_t) isize {
    return sret(linux.dup2(oldfd, newfd));
}

/// pipe(&fds) -> 0 or -errno; fds[0]=read end, fds[1]=write end.
pub inline fn pipe(fds: *[2]i32) isize {
    return sret(linux.pipe(fds));
}

/// pipe2(&fds, flags) -> 0 or -errno (e.g. O.CLOEXEC).
pub inline fn pipe2(fds: *[2]i32, flags: O) isize {
    return sret(linux.pipe2(fds, flags));
}

// ── Stat ────────────────────────────────────────────────────────────────────
//
// The oracle treats the statbuf as an opaque kernel `struct stat` region the
// caller owns (sys.inc:36,67); std.os.linux exposes no public `Stat` re-export
// in this toolchain, so we pass the buffer through raw and let callers read it
// via layout offsets, exactly as the FASM code does.

/// fstat(fd, statbuf) -> 0 or -errno. (`sys_fstat`, sys.inc:37.)
pub inline fn fstat(fd: fd_t, statbuf: *anyopaque) isize {
    return sret(linux.syscall2(.fstat, @bitCast(@as(isize, fd)), @intFromPtr(statbuf)));
}

/// stat(path, statbuf) -> 0 or -errno. (`sys_stat`, sys.inc:68.)
pub inline fn stat(path: [*:0]const u8, statbuf: *anyopaque) isize {
    return sret(linux.syscall2(.stat, @intFromPtr(path), @intFromPtr(statbuf)));
}

// ── Memory ────────────────────────────────────────────────────────────────

/// mmap(addr, len, prot, flags, fd, off) -> address or -errno.
pub inline fn mmap(addr: ?[*]u8, len: usize, prot: PROT, flags: MAP, fd: fd_t, off: i64) isize {
    return sret(linux.mmap(addr, len, prot, flags, fd, off));
}

/// munmap(addr, len) -> 0 or -errno.
pub inline fn munmap(addr: [*]const u8, len: usize) isize {
    return sret(linux.munmap(addr, len));
}

// ── Process ─────────────────────────────────────────────────────────────────

/// fork() -> child pid in parent, 0 in child, or -errno.
pub inline fn fork() isize {
    return sret(linux.fork());
}

/// execve(path, argv, envp) -> never returns on success; -errno on failure.
pub inline fn execve(
    path: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
) isize {
    return sret(linux.execve(path, argv, envp));
}

/// wait4(pid, &status, flags, usage) -> reaped pid or -errno.
pub inline fn wait4(pid: pid_t, status: *u32, flags: u32, usage: ?*rusage) isize {
    return sret(linux.wait4(pid, status, flags, usage));
}

/// kill(pid, sig) -> 0 or -errno.
pub inline fn kill(pid: pid_t, sig: SIG) isize {
    return sret(linux.kill(pid, sig));
}

// ── Polling / control ───────────────────────────────────────────────────────

/// poll(fds, n, timeout_ms) -> ready count, 0 on timeout, or -errno.
pub inline fn poll(fds: [*]pollfd, n: usize, timeout_ms: i32) isize {
    return sret(linux.poll(fds, n, timeout_ms));
}

/// ioctl(fd, request, arg) -> 0/driver value or -errno (TCGETS/TCSETS, …).
pub inline fn ioctl(fd: fd_t, request: u32, arg: usize) isize {
    return sret(linux.ioctl(fd, request, arg));
}

// ── Time ──────────────────────────────────────────────────────────────────

/// nanosleep(req, rem) -> 0 or -errno (-EINTR fills rem with the remainder).
pub inline fn nanosleep(req: *const timespec, rem: ?*timespec) isize {
    return sret(linux.nanosleep(req, rem));
}

/// clock_gettime(clk_id, tp) -> 0 or -errno.
pub inline fn clock_gettime(clk_id: clockid_t, tp: *timespec) isize {
    return sret(linux.clock_gettime(clk_id, tp));
}

// ── Directory / links ───────────────────────────────────────────────────────

/// getdents64(fd, buf, count) -> bytes of dirents, 0 at end, or -errno.
pub inline fn getdents64(fd: fd_t, buf: [*]u8, count: usize) isize {
    return sret(linux.getdents64(fd, buf, count));
}

/// readlink(path, buf, bufsiz) -> bytes written (no NUL) or -errno.
pub inline fn readlink(path: [*:0]const u8, buf: [*]u8, bufsiz: usize) isize {
    return sret(linux.readlink(path, buf, bufsiz));
}

// Non-gated local sanity: a clock_gettime round-trip exercises the signed
// return convention and the timespec re-export without any flaky dependency on
// the environment (CLOCK_MONOTONIC always succeeds). Not added to build.zig's
// attested_tests — Phase-1 Gate 1 names no sys test.
test "sys.__local__" {
    var ts: timespec = undefined;
    const rc = clock_gettime(.MONOTONIC, &ts);
    try std.testing.expect(rc == 0);
    try std.testing.expect(ts.sec >= 0);
}
