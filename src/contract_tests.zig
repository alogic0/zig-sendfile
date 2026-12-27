const std = @import("std");
const Io = std.Io;
const t = std.testing;
const io = t.io;
const sendfile = @import("root.zig");

const Pair = struct {
    tx: Io.net.Stream,
    rx: Io.net.Stream,

    fn open() !Pair {
        var listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
        defer listener.deinit(io);
        const rx = try listener.socket.address.connect(io, .{ .mode = .stream });
        errdefer rx.close(io);
        return .{ .tx = try listener.accept(io), .rx = rx };
    }

    fn close(p: Pair) void {
        p.tx.close(io);
        p.rx.close(io);
    }

    fn expectBytes(p: Pair, expected: []const u8) !void {
        try p.tx.shutdown(io, .send);
        var r = p.rx.reader(io, &.{});
        const actual = try r.interface.allocRemaining(t.allocator, .limited(expected.len + 1));
        defer t.allocator.free(actual);
        try t.expectEqualSlices(u8, expected, actual);
    }
};

test "sendFileAll preserves ranges and framing across read-ahead, buffered fallback and EOF" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const data = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ\x00\xff";
    try tmp.dir.writeFile(io, .{ .sub_path = "data", .data = data });

    for ([_]bool{ false, true }) |immutable| {
        for ([_]Io.File.Reader.Mode{ .streaming, .positional, .streaming_simple, .positional_simple }) |mode| {
            const file = try tmp.dir.openFile(io, "data", .{});
            defer file.close(io);
            var input: [31]u8 = undefined;
            var src = if (mode == mode.toStreaming()) file.readerStreaming(io, &input) else file.reader(io, &input);
            src.mode = mode;
            _ = try src.interface.take(3);
            try t.expect(src.interface.bufferedLen() > 5);

            const pair = try Pair.open();
            defer pair.close();
            var buf: [17]u8 = undefined;
            var writer = sendfile.Writer.init(pair.tx, io, &buf, 2000);
            if (immutable) writer.immutable_files = true;
            const w = &writer.interface;
            try w.writeAll("header");
            try t.expectEqual(0, try w.sendFile(&src, .nothing));
            try t.expectEqual(3, src.logicalPos());
            try t.expectEqual(5, try w.sendFileAll(&src, .limited(5)));
            try t.expectEqual(8, src.logicalPos());
            try w.writeAll("|");
            try t.expectEqual(data.len - 8, try w.sendFileAll(&src, .unlimited));
            try t.expectEqual(data.len, src.logicalPos());
            try t.expectError(error.EndOfStream, w.sendFile(&src, .limited(1)));
            try t.expectEqual(0, try w.sendFileAll(&src, .unlimited));
            try w.writeAll("tail");
            try w.flush();
            try pair.expectBytes("header" ++ data[3..8] ++ "|" ++ data[8..] ++ "tail");
            if (!immutable or mode == mode.toSimple()) try t.expectEqual(0, writer.direct_bytes);
        }
    }
}

test "sendFile reports only file bytes when a header is pending and the limit exceeds EOF" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "data", .data = "skip:body" });
    const file = try tmp.dir.openFile(io, "data", .{});
    defer file.close(io);
    var src = file.reader(io, &.{});
    try src.seekTo(5);

    const pair = try Pair.open();
    defer pair.close();
    var buf: [128]u8 = undefined;
    var writer = sendfile.Writer.init(pair.tx, io, &buf, 0);
    writer.immutable_files = true;
    const w = &writer.interface;
    try w.writeAll("prefix");
    const n = try w.sendFile(&src, .limited(32));
    try t.expect(n <= 4);
    try t.expectEqual(5 + n, src.logicalPos());
    try t.expectEqual(4 - n, try w.sendFileAll(&src, .limited(32)));
    try w.flush();
    try pair.expectBytes("prefixbody");
}

test "unbuffered sendFile copies only the requested bytes on the portable path" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "data", .data = "abcdefgh" });
    const file = try tmp.dir.openFile(io, "data", .{});
    defer file.close(io);
    var src = file.reader(io, &.{});
    const pair = try Pair.open();
    defer pair.close();
    var writer = sendfile.Writer.init(pair.tx, io, &.{}, 2000);
    try t.expectEqual(3, try writer.interface.sendFile(&src, .limited(3)));
    try t.expectEqual(3, src.logicalPos());
    try t.expectEqual(0, writer.direct_bytes);
    try pair.expectBytes("abc");
}

test "sendFileAll times out against a stalled TCP reader" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "large", .{ .read = true });
    defer file.close(io);
    try file.setLength(io, 64 * 1024 * 1024);
    var src = file.reader(io, &.{});
    const pair = try Pair.open();
    defer pair.close();
    var buf: [4096]u8 = undefined;
    var writer = sendfile.Writer.init(pair.tx, io, &buf, 100);
    writer.immutable_files = true;
    try t.expectError(error.WriteFailed, writer.interface.sendFileAll(&src, .unlimited));
    try t.expectEqual(sendfile.FailureKind.timeout, writer.last_error);
}

fn canceledTransfer(writer: *sendfile.Writer, src: *Io.File.Reader) !void {
    // Re-arm cancellation immediately before sendFile, independently of task scheduling.
    var gate: Io.Event = .unset;
    gate.wait(io) catch {
        io.recancel();
    };
    try t.expectError(error.WriteFailed, writer.interface.sendFile(src, .unlimited));
    try t.expectEqual(sendfile.FailureKind.canceled, writer.last_error);
}

test "canceled sendFile leaves the source and socket untouched" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "data", .data = "body" });
    const file = try tmp.dir.openFile(io, "data", .{});
    defer file.close(io);
    var src = file.reader(io, &.{});
    const pair = try Pair.open();
    defer pair.close();
    var buf: [16]u8 = undefined;
    var writer = sendfile.Writer.init(pair.tx, io, &buf, 0);
    writer.immutable_files = true;
    var task = try io.concurrent(canceledTransfer, .{ &writer, &src });
    try task.cancel(io);
    try t.expectEqual(0, src.logicalPos());
    try pair.expectBytes("");
}
