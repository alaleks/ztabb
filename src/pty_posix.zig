//! The POSIX pseudo-terminal: `openpty`, then a forked child that takes the
//! slave side as its controlling terminal.
//!
//! Selected by `pty.zig` on every platform but Windows, which has no such
//! thing and uses ConPTY instead.
//!
//! `Pty.spawn` forks, makes the child a session leader owning the slave as its
//! controlling terminal, and executes the requested program. The parent keeps
//! the master in non-blocking mode so the render loop never stalls on a read.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

/// `TIOCSWINSZ` is an `_IOW('t', 103, struct winsize)` ioctl whose encoding
/// differs between the BSDs (macOS included) and Linux.
const TIOCSWINSZ: c_ulong = switch (builtin.os.tag) {
    .linux => 0x5414,
    else => 0x80087467,
};
const TIOCSCTTY: c_ulong = switch (builtin.os.tag) {
    .linux => 0x540E,
    else => 0x20007461,
};

// The pty layer is inherently POSIX, and `std.posix` in 0.17 no longer wraps
// most of what it needs, so the calls are declared against libc directly. They
// live in a namespace so names like `close` and `write` do not collide with
// `Pty`'s own methods.
const libc = struct {
    extern "c" fn openpty(
        amaster: *c_int,
        aslave: *c_int,
        name: ?[*:0]u8,
        tio: ?*const posix.termios,
        ws: ?*const posix.winsize,
    ) c_int;
    extern "c" fn login_tty(fd: c_int) c_int;
    extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
    extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
    extern "c" fn waitpid(pid: posix.pid_t, status: ?*c_int, options: c_int) posix.pid_t;
    extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
    extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
    extern "c" fn chdir(path: [*:0]const u8) c_int;
    extern "c" fn setsid() posix.pid_t;
    extern "c" fn dup2(old: c_int, new: c_int) c_int;
    extern "c" fn kill(pid: posix.pid_t, sig: c_int) c_int;
    extern "c" fn usleep(usec: c_uint) c_int;
    extern "c" fn poll(fds: [*]PollFd, nfds: c_uint, timeout: c_int) c_int;
    extern "c" fn _exit(code: c_int) noreturn;
    extern "c" var environ: [*:null]?[*:0]const u8;
};

const PollFd = extern struct {
    fd: c_int,
    events: c_short,
    revents: c_short,
};
const POLLIN: c_short = 0x0001;

// Taken from the platform's own definitions rather than written out: the BSD
// and Linux values differ (EAGAIN is 35 on one and 11 on the other, O_NONBLOCK
// 0x4 against 0x800), and hardcoding either set silently misreads the other.
const F_GETFD: c_int = posix.F.GETFD;
const F_SETFD: c_int = posix.F.SETFD;
const FD_CLOEXEC: c_int = posix.FD_CLOEXEC;
const F_GETFL: c_int = posix.F.GETFL;
const F_SETFL: c_int = posix.F.SETFL;
const O_NONBLOCK: c_int = @bitCast(@as(u32, @bitCast(posix.O{ .NONBLOCK = true })));
const SIGHUP: c_int = @backingInt(posix.SIG.HUP);
const SIGKILL: c_int = @backingInt(posix.SIG.KILL);
const WNOHANG: c_int = 1;
const F_OK: c_int = 0;

fn errno() posix.E {
    return @fromBackingInt(@intCast(std.c._errno().*));
}

pub const SpawnError = error{
    OpenPtyFailed,
    ForkFailed,
};

pub const Pty = struct {
    master: posix.fd_t,
    child: posix.pid_t,
    /// Set once the child has been reaped; the tab may then be closed.
    exited: bool = false,
    exit_status: u32 = 0,
    /// Set once `close` has run. Without it a second close would close the
    /// master's descriptor number a second time -- and a descriptor number is
    /// reused as soon as it is free, so the second close would land on whatever
    /// file had been opened since. The Windows side guards this already; the
    /// two sides present one API and have to honour it alike.
    closed: bool = false,
    /// The size the child was last told about.
    cols: u16,
    rows: u16,

    /// Starts `argv[0]` on the slave side of a fresh pty sized `cols` x `rows`.
    ///
    /// `argv` and `extra_env` entries must outlive the call but are not
    /// retained. Caller owns the result and must `close` it.
    pub fn spawn(
        argv: []const [*:0]const u8,
        extra_env: []const [*:0]const u8,
        cols: u16,
        rows: u16,
    ) SpawnError!Pty {
        return spawnInDir(argv, extra_env, cols, rows, null);
    }

    pub fn spawnInDir(
        argv: []const [*:0]const u8,
        extra_env: []const [*:0]const u8,
        cols: u16,
        rows: u16,
        cwd: ?[]const u8,
    ) SpawnError!Pty {
        std.debug.assert(argv.len > 0);

        var master: c_int = -1;
        var slave: c_int = -1;
        const ws = posix.winsize{
            .row = rows,
            .col = cols,
            .xpixel = 0,
            .ypixel = 0,
        };
        if (libc.openpty(&master, &slave, null, null, &ws) < 0) return error.OpenPtyFailed;
        errdefer {
            _ = libc.close(master);
            _ = libc.close(slave);
        }
        // Prevent other tabs' forked shells and ssh children from inheriting
        // this pty's descriptors (a leaked master keeps a closed tab's child alive).
        const mfd = libc.fcntl(master, F_GETFD, @as(c_int, 0));
        if (mfd >= 0) _ = libc.fcntl(master, F_SETFD, mfd | FD_CLOEXEC);
        const sfd = libc.fcntl(slave, F_GETFD, @as(c_int, 0));
        if (sfd >= 0) _ = libc.fcntl(slave, F_SETFD, sfd | FD_CLOEXEC);

        var env = buildEnv(extra_env);
        var cwd_buf: [512:0]u8 = @splat(0);
        var cwd_ptr: ?[*:0]const u8 = null;
        if (cwd) |dir| {
            if (dir.len > 0 and dir.len < cwd_buf.len) {
                @memcpy(cwd_buf[0..dir.len], dir);
                cwd_buf[dir.len] = 0;
                cwd_ptr = &cwd_buf;
            }
        }

        const pid = std.c.fork();
        if (pid < 0) return error.ForkFailed;

        if (pid == 0) {
            // Child: become a session leader owning the slave as its controlling
            // terminal, then hand the fds over as stdin/stdout/stderr.
            _ = libc.close(master);
            if (cwd_ptr) |dir_z| _ = libc.chdir(dir_z);
            childExec(slave, argv, &env);
            // childExec only returns when exec fails; the parent sees the pty
            // close, which it reports as the tab's process exiting.
            libc._exit(127);
        }

        _ = libc.close(slave);
        // Non-blocking: the UI thread polls every tab each frame and must never
        // block on a shell that has nothing to say.
        const flags = libc.fcntl(master, F_GETFL, @as(c_int, 0));
        if (flags >= 0) _ = libc.fcntl(master, F_SETFL, flags | O_NONBLOCK);

        return .{ .master = master, .child = pid, .cols = cols, .rows = rows };
    }

    /// Convenience wrapper: runs the user's login shell.
    pub fn spawnShell(cols: u16, rows: u16) SpawnError!Pty {
        return spawnShellInDir(cols, rows, null);
    }

    /// Runs the user's login shell, starting inside `cwd` when supplied.
    pub fn spawnShellInDir(cols: u16, rows: u16, cwd: ?[]const u8) SpawnError!Pty {
        const shell = defaultShell();
        // `-l` so the shell sources the user's profile and zsh startup files.
        const argv = [_][*:0]const u8{ shell, "-l" };
        const env = [_][*:0]const u8{ "TERM=xterm-256color", "COLORTERM=truecolor" };
        return spawnInDir(&argv, &env, cols, rows, cwd);
    }

    /// Reads whatever the child has produced. Returns 0 when nothing is ready.
    /// Returns `error.Closed` once the child's side of the pty is gone.
    pub fn read(self: *Pty, buf: []u8) error{Closed}!usize {
        return posix.read(self.master, buf) catch |err| switch (err) {
            error.WouldBlock => 0,
            // macOS reports a hung-up pty master as EIO, Linux as EOF.
            error.InputOutput => error.Closed,
            else => error.Closed,
        };
    }

    /// One attempt at handing bytes over, with no waiting at all. Returns how
    /// many the child's end took, which is zero when its buffer is full.
    ///
    /// The master is non-blocking, so this is the whole story: a caller that
    /// must not lose bytes retries, and between tries it has to drain this
    /// pty's output -- a child blocked writing its echo into a pipe nobody has
    /// emptied has stopped reading, and no amount of waiting alone will move it.
    pub fn writeSome(self: *Pty, buf: []const u8) error{Closed}!usize {
        if (buf.len == 0) return 0;
        while (true) {
            const n = libc.write(self.master, buf.ptr, buf.len);
            if (n < 0) {
                const e = errno();
                if (e == .INTR) continue;
                if (e == .AGAIN) return 0;
                return error.Closed;
            }
            if (n == 0) return error.Closed;
            return @intCast(n);
        }
    }

    /// Writes the whole slice, retrying briefly on a full tty buffer. Bytes
    /// that still cannot be delivered are dropped rather than blocking the UI,
    /// which matches what a real terminal does when the reader stalls.
    ///
    /// Right for a keystroke, which is a few bytes and worth nothing if it
    /// arrives late. Not right for a paste: `Tabs.writeAll` delivers those.
    pub fn write(self: *Pty, buf: []const u8) error{Closed}!void {
        var off: usize = 0;
        var stalls: u8 = 0;
        while (off < buf.len) {
            const n = try self.writeSome(buf[off..]);
            if (n == 0) {
                stalls += 1;
                if (stalls > 16) return;
                _ = libc.usleep(1000);
                continue;
            }
            stalls = 0;
            off += n;
        }
    }

    /// Blocks until the child has something to say, or `timeout_ms` passes.
    ///
    /// Used right after a keystroke: a shell echoes within a millisecond or
    /// two, and waiting for it means the character appears in the same frame
    /// as the key press rather than the next one.
    pub fn waitReadable(self: *Pty, timeout_ms: i32) bool {
        var fds = [_]PollFd{.{ .fd = self.master, .events = POLLIN, .revents = 0 }};
        return libc.poll(&fds, 1, timeout_ms) > 0;
    }

    pub fn resize(self: *Pty, cols: u16, rows: u16) void {
        // A window size the child already has is not worth a SIGWINCH: the
        // shell repaints its prompt on every one, and the geometry is
        // recomputed on events that change nothing about it.
        if (cols == self.cols and rows == self.rows) return;
        self.cols = cols;
        self.rows = rows;
        const ws = posix.winsize{
            .row = rows,
            .col = cols,
            .xpixel = 0,
            .ypixel = 0,
        };
        _ = libc.ioctl(self.master, TIOCSWINSZ, &ws);
    }

    /// Reaps the child without blocking. Sets `exited` when it is gone, so a
    /// finished shell does not linger as a zombie for the life of the app.
    pub fn poll(self: *Pty) bool {
        if (self.exited) return true;
        return self.reap(0);
    }

    /// The child's exit code, or null while it runs or when a signal ended it.
    pub fn exitCode(self: *const Pty) ?u8 {
        if (!self.exited) return null;
        // WIFEXITED: the low seven bits are the terminating signal, zero for a
        // normal exit; the code itself sits in the next byte.
        if (self.exit_status & 0x7f != 0) return null;
        return @truncate(self.exit_status >> 8);
    }

    /// Hangs the child up and reaps it, without ever blocking indefinitely.
    ///
    /// Closing the master is the hang-up a real terminal performs, and a shell
    /// exits on it. One that does not -- a program holding SIGHUP, or a shell
    /// waiting on a foreground job of its own -- must not be able to wedge the
    /// window. An unbounded `waitpid` here did exactly that: the app froze on
    /// the key that closes a pane, and again on the way out, which is what the
    /// sampled main thread was sitting in.
    ///
    /// So the wait is bounded and escalates, the way the ConPTY side already
    /// did: ask, then insist.
    pub fn close(self: *Pty) void {
        if (self.closed) return;
        self.closed = true;

        _ = libc.close(self.master);
        if (self.exited) return;

        self.signal(SIGHUP);
        if (self.reap(GRACE_MS)) return;
        self.signal(SIGKILL);
        // SIGKILL cannot be held off, so this is a formality -- but a bounded
        // one, because a process stopped in the kernel still takes a moment.
        if (self.reap(GRACE_MS)) return;
        // Out of patience. The child is on its own; leaving it unreaped costs
        // a zombie until ztabb exits, which is far cheaper than never
        // returning from here.
        self.exited = true;
    }

    /// How long a closing pane gives its shell before insisting.
    const GRACE_MS: u32 = 200;
    const POLL_MS: u32 = 2;

    /// Signals the child's whole process group, falling back to the child
    /// alone.
    ///
    /// The group matters: the process holding the terminal is usually the
    /// shell's foreground job rather than the shell, and it is a grandchild of
    /// ztabb's, not something we can name. The child leads a group of its own,
    /// having been made a session leader when it was spawned.
    fn signal(self: *Pty, sig: c_int) void {
        if (libc.kill(-self.child, sig) == 0) return;
        _ = libc.kill(self.child, sig);
    }

    /// Reaps the child, waiting up to `ms` for it. Returns whether it is gone.
    fn reap(self: *Pty, ms: u32) bool {
        var waited: u32 = 0;
        while (true) {
            var status: c_int = 0;
            const got = libc.waitpid(self.child, &status, WNOHANG);
            if (got == self.child) {
                self.exited = true;
                self.exit_status = @bitCast(status);
                return true;
            }
            if (got < 0) {
                if (errno() == .INTR) continue;
                // ECHILD: somebody already reaped it, which is just as good.
                self.exited = true;
                return true;
            }
            if (waited >= ms) return false;
            _ = libc.usleep(POLL_MS * 1000);
            waited += POLL_MS;
        }
    }
};

/// A copy of the parent environment with `extra` entries overriding any
/// same-named variable. The strings live in a fixed buffer owned by the caller
/// because the child may not allocate between `fork` and `exec`.
const Env = struct {
    entries: [MAX_ENV:null]?[*:0]const u8,

    const MAX_ENV = 512;
};

fn buildEnv(extra: []const [*:0]const u8) Env {
    var env: Env = .{ .entries = @splat(null) };
    var n: usize = 0;

    for (extra) |e| {
        if (n == Env.MAX_ENV) break;
        env.entries[n] = e;
        n += 1;
    }

    const it = libc.environ;
    var i: usize = 0;
    outer: while (it[i]) |entry| : (i += 1) {
        if (n == Env.MAX_ENV) break;
        const name = nameOf(std.mem.span(entry));
        for (extra) |e| {
            if (std.mem.eql(u8, name, nameOf(std.mem.span(e)))) continue :outer;
        }
        env.entries[n] = entry;
        n += 1;
    }
    return env;
}

fn nameOf(entry: []const u8) []const u8 {
    const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return entry;
    return entry[0..eq];
}

/// Runs in the forked child. Only async-signal-safe calls are allowed here.
fn childExec(slave: c_int, argv: []const [*:0]const u8, env: *Env) void {
    // login_tty does setsid + TIOCSCTTY + dup2 of 0/1/2 in one step.
    if (libc.login_tty(slave) < 0) {
        _ = libc.setsid();
        _ = libc.ioctl(slave, TIOCSCTTY, @as(c_int, 0));
        _ = libc.dup2(slave, 0);
        _ = libc.dup2(slave, 1);
        _ = libc.dup2(slave, 2);
        if (slave > 2) _ = libc.close(slave);
    }

    var cargv: [64:null]?[*:0]const u8 = @splat(null);
    const count = @min(argv.len, cargv.len);
    for (argv[0..count], 0..) |a, i| cargv[i] = a;

    // execvp searches $PATH; the child's environment is installed first so the
    // new program sees TERM and friends.
    libc.environ = @ptrCast(&env.entries);
    _ = libc.execvp(argv[0], &cargv);
}

/// `$SHELL`, falling back to zsh (the macOS default) and then to sh.
pub fn defaultShell() [*:0]const u8 {
    if (std.c.getenv("SHELL")) |s| {
        if (s[0] != 0) return s;
    }
    if (fileExists("/bin/zsh")) return "/bin/zsh";
    return "/bin/sh";
}

fn fileExists(path: [*:0]const u8) bool {
    return libc.access(path, F_OK) == 0;
}

// -- tests -----------------------------------------------------------------

const testing = std.testing;

test "closing a child that holds SIGHUP still returns, and still kills it" {
    // The hang-up is a request, and a program is entitled to refuse it: a
    // shell with `trap '' HUP` set, or one waiting on a foreground job that
    // ignores it. `close` used to wait for such a child for ever, which froze
    // the window on the key that closes a pane and again on the way out.
    //
    // It lives here rather than beside the cross-platform pty tests because it
    // is about SIGHUP, which only this half of the world has.
    const argv = [_][*:0]const u8{ "/bin/sh", "-c", "trap '' HUP; while :; do sleep 1; done" };
    var pty = try Pty.spawn(&argv, &.{}, 80, 24);
    const child = pty.child;

    // Give the shell time to install the trap, or it dies to the default
    // action and proves nothing.
    for (0..200) |_| {
        var buf: [64]u8 = undefined;
        _ = pty.read(&buf) catch break;
        _ = pty.waitReadable(2);
    }

    pty.close();
    try testing.expect(pty.exited);
    // Reaped, so the pid is no longer ours to signal. Anything else means it
    // was left running.
    try testing.expect(libc.kill(child, 0) != 0);
}

test "nameOf splits at the first equals sign" {
    try testing.expectEqualStrings("TERM", nameOf("TERM=xterm-256color"));
    try testing.expectEqualStrings("PATH", nameOf("PATH=/usr/bin:/bin"));
    try testing.expectEqualStrings("BARE", nameOf("BARE"));
    try testing.expectEqualStrings("", nameOf("=leading"));
}

test "buildEnv puts overrides first and drops the inherited duplicate" {
    const extra = [_][*:0]const u8{"TERM=ztabb-test"};
    const env = buildEnv(&extra);
    try testing.expectEqualStrings("TERM=ztabb-test", std.mem.span(env.entries[0].?));

    var seen_term: usize = 0;
    var i: usize = 0;
    while (env.entries[i]) |e| : (i += 1) {
        if (std.mem.eql(u8, "TERM", nameOf(std.mem.span(e)))) seen_term += 1;
    }
    try testing.expectEqual(@as(usize, 1), seen_term);
    try testing.expect(i < Env.MAX_ENV);
}

test "spawn sets FD_CLOEXEC on master so other children never inherit it" {
    const argv = [_][*:0]const u8{ "/bin/cat", "-u" };
    var pty = try Pty.spawn(&argv, &.{}, 80, 24);
    defer pty.close();
    const flags = libc.fcntl(pty.master, F_GETFD, @as(c_int, 0));
    try testing.expect(flags >= 0);
    try testing.expect((flags & FD_CLOEXEC) != 0);
}
