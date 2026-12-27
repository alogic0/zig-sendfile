//! A deadline-aware socket writer with opt-in Linux sendfile.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const version = "0.1.0";
pub const FailureKind = enum { none, timeout, canceled, io };

pub fn classifyError(err: anyerror) FailureKind {
    return switch (err) {
        error.Timeout => .timeout,
        error.Canceled => .canceled,
        else => .io,
    };
}

pub fn deadline(io: Io, ms: u32) Io.Timeout {
    if (ms == 0) return .none;
    const timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(ms) } };
    return timeout.toDeadline(io);
}

pub fn expired(io: Io, timeout: Io.Timeout) bool {
    const left = timeout.toDurationFromNow(io) orelse return false;
    return left.raw.nanoseconds <= 0;
}

pub fn checkDeadline(io: Io, timeout: Io.Timeout) error{ Canceled, Timeout }!void {
    try io.checkCancel();
    if (expired(io, timeout)) return error.Timeout;
}

fn operate(io: Io, operation: Io.Operation, timeout: Io.Timeout) !Io.Operation.Result {
    try checkDeadline(io, timeout);
    var storage: [1]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    // A timed-out operation may still reference the caller's buffers.
    defer batch.cancel(io);
    batch.addAt(0, operation);
    try batch.awaitConcurrent(io, timeout);
    return batch.next().?.result;
}

/// The caller owns the socket and buffer. Give this writer exclusive use of
/// the socket, including any duplicated handles, until the transfer finishes.
pub const Writer = struct {
    io: Io,
    socket: Io.net.Stream,
    /// Absolute deadline, initialized lazily. Clear after flushing to start
    /// another transfer with a fresh deadline.
    timeout: ?Io.Timeout = null,
    timeout_ms: u32,
    last_error: FailureKind = .none,
    /// Enable direct transfers for files passed through interface.sendFile.
    /// Their contents must remain unchanged until the peer consumes them.
    immutable_files: bool = false,
    /// Cumulative bytes handed directly to the kernel by sendfile.
    direct_bytes: u64 = 0,
    interface: Io.Writer,

    const vtable: Io.Writer.VTable = .{ .drain = drain, .sendFile = sendFile };

    /// A zero timeout disables expiry. Cancellation still applies.
    /// Supply a nonempty output buffer when using interface.sendFileAll.
    pub fn init(socket: Io.net.Stream, io: Io, buffer: []u8, ms: u32) Writer {
        return .{ .io = io, .socket = socket, .timeout_ms = ms, .interface = .{ .vtable = &vtable, .buffer = buffer } };
    }

    const FileError = error{ ShortRead, WriteFailed };

    fn check(self: *Writer) Io.Writer.Error!void {
        checkDeadline(self.io, self.timeout.?) catch |err| {
            self.last_error = classifyError(err);
            return error.WriteFailed;
        };
    }

    fn sendFile(w: *Io.Writer, src: *Io.File.Reader, limit: Io.Limit) Io.Writer.FileError!usize {
        if (limit == .nothing) return 0;
        const self: *Writer = @alignCast(@fieldParentPtr("interface", w));
        self.last_error = .none;
        if (self.timeout == null) self.timeout = deadline(self.io, self.timeout_ms);
        try self.check();

        // src.pos includes read-ahead. Consume those bytes before a syscall
        // can use the underlying descriptor's position.
        const ready = limit.sliceConst(src.interface.buffered());
        if (ready.len != 0) {
            const n = try w.write(ready);
            src.interface.toss(n);
            return n;
        }
        if (self.immutable_files and builtin.os.tag == .linux) {
            try w.flush();
            const sent = trySendFile(w, src, @backingInt(limit)) catch |err| switch (err) {
                error.ShortRead => return error.EndOfStream,
                error.WriteFailed => return error.WriteFailed,
            };
            if (sent) |n| {
                if (n != 0) return @intCast(n);
                // EAGAIN. Stage one window below, then drain it through the
                // cancellable socket operation before retrying sendfile.
            }
        }
        if (w.buffer.len != 0) return w.sendFileReading(src, limit);

        // Single sendFile calls also work on an unbuffered writer.
        var scratch: [4096]u8 = undefined;
        var vec = [_][]u8{limit.slice(&scratch)};
        const n = try src.interface.readVec(&vec);
        try w.writeAll(scratch[0..n]);
        return n;
    }

    fn pollSignal(mask: *const std.os.linux.sigset_t) std.os.linux.E {
        const linux = std.os.linux;
        // Use the native timeout layout with the original syscall. Some
        // newer 32-bit architectures expose only the time64 variant.
        const native = @hasField(linux.SYS, "rt_sigtimedwait");
        const wait = if (native) .rt_sigtimedwait else .rt_sigtimedwait_time64;
        const Timespec = if (native) linux.timespec else linux.kernel_timespec;
        const zero: Timespec = .{ .sec = 0, .nsec = 0 };
        while (true) {
            const rc = linux.syscall4(wait, @intFromPtr(mask), 0, @intFromPtr(&zero), @sizeOf(linux.sigset_t));
            const err = linux.errno(rc);
            if (err != .INTR) return err;
        }
    }

    /// Explicitly opt into an immutable, unbuffered range after the initial
    /// socket drain, independently of immutable_files. Contents must remain
    /// stable until consumed by the peer. Used by custom framing protocols.
    /// Null declines the fast path. A partial count (including zero) means
    /// the caller must use its ordinary timed writer to wait for capacity.
    pub fn trySendFile(w: *Io.Writer, src: *Io.File.Reader, count: u64) FileError!?u64 {
        if (comptime builtin.os.tag != .linux) return null;
        if (w.vtable != &vtable or w.end != 0 or src.interface.bufferedLen() != 0) return null;
        if (src.mode != .streaming and src.mode != .positional) return null;
        const self: *Writer = @alignCast(@fieldParentPtr("interface", w));
        if (self.timeout == null) return null;

        const linux = std.os.linux;
        // A sandbox can permit masking SIGPIPE but deny consuming it.
        // Probe an empty signal set before we risk generating a signal.
        const empty = linux.sigemptyset();
        if (pollSignal(&empty) != .AGAIN) return null;

        // sendfile has no MSG_DONTWAIT. This worker exclusively owns the
        // connection. Restore the flags before ordinary I/O or reuse.
        const fd = self.socket.socket.handle;
        const flags = linux.fcntl(fd, linux.F.GETFL, 0);
        if (linux.errno(flags) != .SUCCESS) return null;
        const nonblock = 1 << @bitOffsetOf(linux.O, "NONBLOCK");
        if (flags & nonblock != 0) return self.sendFileNonblocking(src, count);
        if (linux.fcntl(fd, linux.F.SETFL, flags | nonblock) != 0) return null;
        const result = self.sendFileNonblocking(src, count);
        if (linux.fcntl(fd, linux.F.SETFL, flags) != 0) {
            self.last_error = .io;
            return error.WriteFailed;
        }
        return result;
    }

    fn sendFileNonblocking(self: *Writer, src: *Io.File.Reader, count: u64) FileError!?u64 {
        const linux = std.os.linux;
        var offset = std.math.cast(linux.off_t, src.pos) orelse return null;
        const off = if (src.mode == .positional) &offset else null;
        var sent: u64 = 0;
        while (sent < count) {
            try self.check();
            // Bound the work between deadline and cancellation checks.
            const size: usize = @intCast(@min(count - sent, 1024 * 1024));
            // sendfile also lacks MSG_NOSIGNAL. Mask SIGPIPE only on this
            // thread around the syscall. Leave an application's blocked
            // signals alone and never change process signal dispositions.
            var mask = linux.sigemptyset();
            linux.sigaddset(&mask, .PIPE);
            var prior: linux.sigset_t = undefined;
            if (linux.sigprocmask(linux.SIG.BLOCK, &mask, &prior) != 0 or linux.sigismember(&prior, .PIPE))
                return if (sent == 0) null else sent;
            defer _ = linux.sigprocmask(linux.SIG.UNBLOCK, &mask, null);
            const rc = linux.sendfile(self.socket.socket.handle, src.file.handle, off, size);
            if (linux.errno(rc) == .PIPE or (rc != 0 and rc < size)) {
                // An early disconnect can also produce a partial count.
                // Consume a pending SIGPIPE without waiting before unmasking.
                _ = pollSignal(&mask);
            }
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) {
                        src.size = src.pos;
                        // Report previous progress before signaling EOF on
                        // the next call, especially for an unlimited copy.
                        if (sent != 0) return sent;
                        return error.ShortRead;
                    }
                    sent += rc;
                    src.pos += rc;
                    self.direct_bytes +|= rc;
                },
                .INTR => continue,
                .AGAIN => return sent,
                // Let the regular reader handle unsupported filesystems
                // and report source errors at the current byte position.
                .NOSYS, .OPNOTSUPP, .INVAL, .SPIPE, .IO, .PERM, .NXIO, .OVERFLOW => return if (sent == 0) null else sent,
                else => {
                    self.last_error = .io;
                    return error.WriteFailed;
                },
            }
        }
        return sent;
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *Writer = @alignCast(@fieldParentPtr("interface", w));
        self.last_error = .none;
        // Even an immediately successful send starts the write phase.
        if (self.timeout == null) self.timeout = deadline(self.io, self.timeout_ms);

        if (comptime builtin.os.tag == .linux) {
            const linux = std.os.linux;
            const fd: linux.fd_t = self.socket.socket.handle;
            var iov: [16]std.posix.iovec_const = undefined;
            var iov_len: usize = 0;

            const header = w.buffered();
            if (header.len != 0) {
                iov[iov_len] = .{ .base = header.ptr, .len = header.len };
                iov_len += 1;
            }
            for (data[0 .. data.len - 1]) |bytes| {
                if (bytes.len == 0) continue;
                if (iov_len == iov.len) break;
                iov[iov_len] = .{ .base = bytes.ptr, .len = bytes.len };
                iov_len += 1;
            }
            var splat_buf: [64]u8 = undefined;
            const pattern = data[data.len - 1];
            if (pattern.len != 0 and splat != 0 and iov_len < iov.len) {
                if (splat == 1) {
                    iov[iov_len] = .{ .base = pattern.ptr, .len = pattern.len };
                    iov_len += 1;
                } else if (pattern.len == 1) {
                    const chunk_len = @min(splat_buf.len, splat);
                    @memset(splat_buf[0..chunk_len], pattern[0]);
                    var rem = splat;
                    while (rem > 0 and iov_len < iov.len) {
                        const n = @min(rem, chunk_len);
                        iov[iov_len] = .{ .base = &splat_buf, .len = n };
                        iov_len += 1;
                        rem -= n;
                    }
                } else {
                    var rem = splat;
                    while (rem > 0 and iov_len < iov.len) : (rem -= 1) {
                        iov[iov_len] = .{ .base = pattern.ptr, .len = pattern.len };
                        iov_len += 1;
                    }
                }
            }

            if (iov_len == 0) return 0;

            const flags: u32 = linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL;
            while (true) {
                try self.check();
                const rc: usize = if (iov_len == 1)
                    linux.sendto(fd, iov[0].base, iov[0].len, flags, null, 0)
                else blk: {
                    var msg: linux.msghdr_const = .{
                        .name = null,
                        .namelen = 0,
                        .iov = &iov,
                        .iovlen = iov_len,
                        .control = null,
                        .controllen = 0,
                        .flags = 0,
                    };
                    break :blk linux.sendmsg(fd, &msg, flags);
                };
                switch (linux.errno(rc)) {
                    .SUCCESS => return w.consume(rc),
                    .INTR => continue,
                    .AGAIN => break,
                    else => {
                        self.last_error = .io;
                        return error.WriteFailed;
                    },
                }
            }
        }

        const result = operate(self.io, .{ .net_write = .{ .socket_handle = self.socket.socket.handle, .header = w.buffered(), .data = data, .splat = splat } }, self.timeout.?) catch |err| {
            self.last_error = classifyError(err);
            return error.WriteFailed;
        };
        const written = result.net_write catch |err| {
            self.last_error = classifyError(err);
            return error.WriteFailed;
        };
        return w.consume(written);
    }
};

test "nonblocking file transfer yields on backpressure and restores flags on timeout and disconnect" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const t = std.testing;
    const linux = std.os.linux;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const payload: [128 * 1024]u8 = @splat('a');
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = &payload });
    const file = try tmp.dir.openFile(t.io, "file", .{});
    defer file.close(t.io);
    var reader = file.reader(t.io, &.{});

    var fds: [2]linux.fd_t = undefined;
    try t.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    defer for (fds) |fd| {
        _ = linux.close(fd);
    };
    const send_size: c_int = 4096;
    try t.expectEqual(0, linux.setsockopt(fds[0], linux.SOL.SOCKET, linux.SO.SNDBUF, std.mem.asBytes(&send_size), @sizeOf(c_int)));
    const flags = linux.fcntl(fds[0], linux.F.GETFL, 0);
    const peer: Io.net.Stream = .{ .socket = .{ .handle = fds[0], .address = try Io.net.IpAddress.parse("127.0.0.1", 0) } };
    var writer = Writer.init(peer, t.io, &.{}, 2000);
    const out = &writer.interface;
    try t.expectEqual(null, try Writer.trySendFile(out, &reader, payload.len));
    writer.timeout = deadline(t.io, 2000);
    {
        var mask = linux.sigemptyset();
        linux.sigaddset(&mask, .PIPE);
        var prior: linux.sigset_t = undefined;
        try t.expectEqual(0, linux.sigprocmask(linux.SIG.BLOCK, &mask, &prior));
        defer _ = linux.sigprocmask(linux.SIG.SETMASK, &prior, null);
        try t.expectEqual(null, try Writer.trySendFile(out, &reader, payload.len));
        // A blocked SIGPIPE must decline direct transfers without losing
        // the user-visible write or changing the caller's signal mask.
        writer.immutable_files = true;
        try t.expectEqual(1, try out.sendFile(&reader, .limited(1)));
        var byte: [1]u8 = undefined;
        try t.expectEqual(1, linux.recvfrom(fds[1], &byte, 1, linux.MSG.DONTWAIT, null, null));
        try t.expectEqual(payload[0], byte[0]);
        try t.expectEqual(0, writer.direct_bytes);
        var current: linux.sigset_t = undefined;
        try t.expectEqual(0, linux.sigprocmask(linux.SIG.BLOCK, null, &current));
        try t.expect(linux.sigismember(&current, .PIPE));
    }
    var original: linux.sigset_t = undefined;
    try t.expectEqual(0, linux.sigprocmask(linux.SIG.BLOCK, null, &original));
    const empty = linux.sigemptyset();
    if (linux.sigismember(&original, .PIPE) or Writer.pollSignal(&empty) != .AGAIN) {
        try t.expectEqual(null, try Writer.trySendFile(out, &reader, payload.len));
        return;
    }
    try reader.seekTo(payload.len);
    try t.expectError(error.ShortRead, Writer.trySendFile(out, &reader, 1));
    try t.expectEqual(flags, linux.fcntl(fds[0], linux.F.GETFL, 0));
    try reader.seekTo(0);
    const n = (try Writer.trySendFile(out, &reader, payload.len)) orelse return error.FastPathUnavailable;
    try t.expect(n > 0 and n < payload.len);
    try t.expectEqual(n, reader.logicalPos());
    try t.expectEqual(n, writer.direct_bytes);
    try t.expectEqual(flags, linux.fcntl(fds[0], linux.F.GETFL, 0));

    writer.timeout = .{ .deadline = .now(t.io, .awake) };
    try t.expectError(error.WriteFailed, Writer.trySendFile(out, &reader, payload.len - n));
    try t.expectEqual(FailureKind.timeout, writer.last_error);
    try t.expectEqual(n, reader.logicalPos());
    try t.expectEqual(flags, linux.fcntl(fds[0], linux.F.GETFL, 0));

    writer.timeout = deadline(t.io, 2000);
    try t.expectEqual(0, linux.shutdown(fds[1], linux.SHUT.RD));
    try t.expectError(error.WriteFailed, Writer.trySendFile(out, &reader, payload.len - n));
    try t.expectEqual(FailureKind.io, writer.last_error);
    try t.expectEqual(n, reader.logicalPos());
    try t.expectEqual(flags, linux.fcntl(fds[0], linux.F.GETFL, 0));
    var final: linux.sigset_t = undefined;
    try t.expectEqual(0, linux.sigprocmask(linux.SIG.BLOCK, null, &final));
    try t.expectEqual(original, final);
}

test {
    _ = @import("contract_tests.zig");
}
