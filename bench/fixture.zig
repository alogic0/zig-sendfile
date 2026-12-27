//! Loopback GET fixture for comparing the two modes of one Writer binary.
const std = @import("std");
const Io = std.Io;
const sendfile = @import("sendfile");
const mib = 1024 * 1024;

// A varying, reproducible payload makes repeats, omissions and offset errors
// observable in zig-http-bench's byte-for-byte check.
fn prepare(io: Io, dir: Io.Dir, path: []const u8, size: usize) !void {
    if (size != mib and size != 16 * mib) return error.BadSize;
    const file = try dir.createFile(io, path, .{ .exclusive = true });
    defer file.close(io);
    var rng = std.Random.DefaultPrng.init(4289);
    var block: [64 * 1024]u8 = undefined;
    for (0..size / block.len) |_| {
        rng.random().bytes(&block);
        try file.writeStreamingAll(io, &block);
    }
}

const Fixture = struct {
    io: Io,
    file: Io.File,
    size: usize,
    direct: bool,

    fn connection(self: Fixture, stream: Io.net.Stream) !void {
        defer stream.close(self.io);
        var rbuf: [4096]u8 = undefined;
        var wbuf: [64 * 1024]u8 = undefined;
        var reader = stream.reader(self.io, &rbuf);
        while (true) {
            var writer = sendfile.Writer.init(stream, self.io, &wbuf, 5000);
            writer.immutable_files = self.direct;
            var http = std.http.Server.init(&reader.interface, &writer.interface);
            var req = http.receiveHead() catch |err| switch (err) {
                error.HttpConnectionClosing => return,
                else => return err,
            };
            if (req.head.method != .GET or !std.mem.eql(u8, req.head.target, "/") or
                (req.head.content_length orelse 0) != 0 or req.head.transfer_encoding != .none)
            {
                return req.respond("", .{ .status = .bad_request, .keep_alive = false });
            }
            const close = if (req.head.keep_alive) "" else "connection: close\r\n";
            try writer.interface.print("HTTP/1.1 200 OK\r\n{s}content-length: {d}\r\n\r\n", .{ close, self.size });
            // Positional readers share an immutable file without a shared offset.
            var src = self.file.reader(self.io, &.{});
            const n = try writer.interface.sendFileAll(&src, .limited(self.size));
            if (n != self.size) return error.ShortTransfer;
            try writer.interface.flush();
            if ((writer.direct_bytes != 0) != self.direct) return error.WrongTransferPath;
            if (!req.head.keep_alive) return;
        }
    }

    fn worker(self: Fixture, stream: Io.net.Stream) void {
        self.connection(stream) catch |err| switch (err) {
            error.WrongTransferPath => std.process.fatal("Unexpected direct byte count, aborting comparison", .{}),
            else => std.log.err("transfer failed ({s})", .{@errorName(err)}),
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const io = init.io;
    if (args.len == 4 and std.mem.eql(u8, args[1], "prepare")) {
        const size = try std.fmt.parseUnsigned(u8, args[3], 10);
        return prepare(io, .cwd(), args[2], @as(usize, size) * mib);
    }
    if (args.len != 3) return error.BadArguments;
    const mode = std.meta.stringToEnum(enum { direct, buffered }, args[1]) orelse return error.BadMode;
    const file = try Io.Dir.cwd().openFile(io, args[2], .{});
    defer file.close(io);
    const size = (try file.stat(io)).size;
    if (size != mib and size != 16 * mib) return error.BadSize;
    const fixture = Fixture{ .io = io, .file = file, .size = @intCast(size), .direct = mode == .direct };
    var server = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer server.deinit(io);
    var peers: Io.Group = .init;
    defer peers.cancel(io);
    var port: [8]u8 = undefined;
    try Io.File.stdout().writeStreamingAll(io, try std.fmt.bufPrint(&port, "{d}\n", .{server.socket.address.getPort()}));
    while (true) {
        const stream = try server.accept(io);
        errdefer stream.close(io);
        try peers.concurrent(io, Fixture.worker, .{ fixture, stream });
    }
}

test "reused connections restart the file and preserve all bytes" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try prepare(io, tmp.dir, "file", mib);
    const file = try tmp.dir.openFile(io, "file", .{});
    defer file.close(io);
    const fixture = Fixture{ .io = io, .file = file, .size = mib, .direct = false };
    const expected = try tmp.dir.readFileAlloc(io, "file", t.allocator, .limited(mib + 1));
    defer t.allocator.free(expected);
    try t.expectEqual(mib, expected.len);
    try t.expect(!std.mem.eql(u8, expected[0..65536], expected[65536..131072]));

    var listener = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    const accepted = try listener.accept(io);
    var future = io.concurrent(Fixture.connection, .{ fixture, accepted }) catch |err| {
        accepted.close(io);
        return err;
    };
    defer _ = future.cancel(io) catch {};
    var buf: [4096]u8 = undefined;
    var reader = stream.reader(io, &buf);
    var writer = stream.writer(io, &.{});
    inline for (.{ "", "connection: close\r\n" }) |close| {
        try writer.interface.writeAll("GET / HTTP/1.1\r\nHost: localhost\r\n" ++ close ++ "\r\n");
        try writer.interface.flush();
        const head = "HTTP/1.1 200 OK\r\n" ++ close ++ "content-length: 1048576\r\n\r\n";
        try t.expectEqualStrings(head, try reader.interface.take(head.len));
        var chunks = std.mem.window(u8, expected, buf.len, buf.len);
        while (chunks.next()) |chunk| try t.expectEqualSlices(u8, chunk, try reader.interface.take(chunk.len));
    }
    try future.await(io);
}
