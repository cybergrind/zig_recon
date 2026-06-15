//! proc.zig — subprocess capture over raw syscalls (PLAN.md §2.2 LAYER 1).
//!
//! Port target: the FASM oracle `src/os/proc.inc` (`exec_capture`, proc.inc:13-155):
//! pipe / fork / dup2 / execve / wait4. Built on the LAYER-0 `os/sys.zig`
//! raw-syscall wrappers; used to shell out to `tmux` and `git`.
//!
//! Layer-1: depends only on LAYER-0 `os/sys.zig` (and std for testing).
//!
//! Semantics replicated exactly from the oracle:
//!   pipe(&fds) → fork().
//!   CHILD: close fds[0] (read end), dup2(fds[1], 1), close fds[1],
//!          execve(argv0, argv, NULL); if exec returns, exit(127).
//!   PARENT: close fds[1] (write end) so read() sees EOF when the child exits,
//!           read fds[0] into buf in a loop until full or EOF (stop on error),
//!           close fds[0], wait4(pid, &status, 0, NULL).
//!   Status decode: low 7 bits == 0 ⇒ WIFEXITED, exit code = (status >> 8) & 0xFF;
//!                  otherwise (terminated by signal) ⇒ 128 + (status & 0x7F).
//!   pipe / fork failure ⇒ negative -errno propagated via `.err`.

const std = @import("std");
const sys = @import("sys.zig");

/// Result of `execCapture`. Mirrors the oracle's two-register return
/// (rax = bytes_read, rdx = exit_status) as an explicit tagged union so the
/// raw-isize sign convention from the syscall layer is decoded once, here.
pub const Result = union(enum) {
    /// Child spawned and reaped. `bytes` = bytes captured into the caller's
    /// buffer; `status` = decoded exit status (exit code, or 128 + signal).
    ok: struct { bytes: usize, status: u32 },
    /// pipe()/fork() failed before any child existed; carries the raw -errno
    /// (matching the oracle's `rax = -errno` / generic `-1` error returns).
    err: isize,
};

/// execCapture — spawn `argv0` with stdout wired to a pipe, capture up to
/// `buf.len` bytes of its stdout into `buf`, and reap it.
///
/// `argv` is a NULL-terminated `[*:null]const ?[*:0]const u8` array (argv[0]
/// conventionally equals `argv0`); the child's environment is NULL (envp = 0),
/// exactly as the oracle passes.
pub fn execCapture(
    argv0: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    buf: []u8,
) Result {
    var fds: [2]i32 = undefined;

    // pipe(&fds): fds[0] = read end, fds[1] = write end.
    {
        const rc = sys.pipe(&fds);
        if (rc < 0) return .{ .err = rc }; // .err_pipe: rax already -errno
    }
    const read_fd: sys.fd_t = fds[0];
    const write_fd: sys.fd_t = fds[1];

    // fork()
    const pid = sys.fork();
    if (pid < 0) {
        // .err_fork: close both ends to leak nothing, return generic -1.
        _ = sys.close(read_fd);
        _ = sys.close(write_fd);
        return .{ .err = -1 };
    }

    if (pid == 0) {
        // ---- child ----
        _ = sys.close(read_fd); // close pipe[0] (read end)
        _ = sys.dup2(write_fd, 1); // wire stdout to pipe write end
        _ = sys.close(write_fd); // close pipe[1] original
        // execve(argv0, argv, NULL)
        const empty_env = @as([*:null]const ?[*:0]const u8, @ptrCast(&[_:null]?[*:0]const u8{}));
        _ = sys.execve(argv0, argv, empty_env);
        // if exec returns, exit 127. sys.zig (LAYER 0) exposes no exit wrapper;
        // call the raw kernel exit directly (this file is the only one in scope
        // and must not modify sys.zig).
        std.os.linux.exit(127);
    }

    // ---- parent ----
    const child_pid: sys.pid_t = @intCast(pid);
    // close write end so read sees EOF when child finishes
    _ = sys.close(write_fd);

    // read in a loop until full or EOF
    var bytes_read: usize = 0;
    while (true) {
        const remaining = buf.len - bytes_read;
        if (remaining == 0) break; // buffer full
        const rc = sys.read(read_fd, buf.ptr + bytes_read, remaining);
        if (rc == 0) break; // EOF
        if (rc < 0) break; // error: stop
        bytes_read += @intCast(rc);
    }

    // close pipe read end
    _ = sys.close(read_fd);

    // wait4(pid, &status, 0, NULL)
    var status: u32 = 0;
    _ = sys.wait4(child_pid, &status, 0, null);

    // Decode status. Low 7 bits == 0 ⇒ WIFEXITED; else terminated by signal.
    var exit_status: u32 = undefined;
    const sig = status & 0x7F;
    if (sig == 0) {
        // exited normally: exit code = (status >> 8) & 0xFF
        exit_status = (status >> 8) & 0xFF;
    } else {
        // report 128 + signal
        exit_status = 128 + (sig & 0xFF);
    }

    return .{ .ok = .{ .bytes = bytes_read, .status = exit_status } };
}

test "proc.exec" {
    var buf: [64]u8 = undefined;

    // /usr/bin/echo hello → "hello\n", exit 0.
    const path_echo: [*:0]const u8 = "/usr/bin/echo";
    const arg_hello: [*:0]const u8 = "hello";
    const argv_echo = [_:null]?[*:0]const u8{ path_echo, arg_hello };
    const r1 = execCapture(path_echo, &argv_echo, &buf);
    try std.testing.expect(r1 == .ok);
    try std.testing.expectEqual(@as(usize, 6), r1.ok.bytes);
    try std.testing.expectEqual(@as(u8, 'h'), buf[0]);
    try std.testing.expectEqual(@as(u8, 0x0A), buf[5]);
    try std.testing.expectEqual(@as(u32, 0), r1.ok.status);

    // /usr/bin/true → 0 bytes, status 0.
    const path_true: [*:0]const u8 = "/usr/bin/true";
    const argv_true = [_:null]?[*:0]const u8{path_true};
    const r2 = execCapture(path_true, &argv_true, &buf);
    try std.testing.expect(r2 == .ok);
    try std.testing.expectEqual(@as(usize, 0), r2.ok.bytes);
    try std.testing.expectEqual(@as(u32, 0), r2.ok.status);

    // /usr/bin/false → status 1.
    const path_false: [*:0]const u8 = "/usr/bin/false";
    const argv_false = [_:null]?[*:0]const u8{path_false};
    const r3 = execCapture(path_false, &argv_false, &buf);
    try std.testing.expect(r3 == .ok);
    try std.testing.expectEqual(@as(u32, 1), r3.ok.status);
}
