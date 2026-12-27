# zig-sendfile

A socket writer for Zig 0.17.1 that implements the `std.Io.Writer` file
transfer interface. It works with `std.Io.Threaded` and needs no compiler
or standard library changes. The original timed writer came from
`zig-http-server` at `6c5ac71`. The package has no HTTP dependency.

## Use it

For a local checkout, add `.sendfile = .{ .path = "../zig-sendfile" }`
to your application's `build.zig.zon` dependencies. For a portable build,
put a copy inside your package or run
`zig fetch --save=sendfile file:/absolute/path/to/zig-sendfile-0.1.0.tar.gz`
with a source archive accessible to each build machine.

In `build.zig`, import the module into your executable or library.

```zig
const dep = b.dependency("sendfile", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("sendfile", dep.module("sendfile"));
```

The caller in this example owns the connected stream and open file.
It guarantees that the file contents stay unchanged until the peer
consumes the bytes.

```zig
const std = @import("std");
const sendfile = @import("sendfile");

fn sendRange(io: std.Io, stream: std.Io.net.Stream, file: std.Io.File, offset: u64, length: usize) !void {
    var buf: [64 * 1024]u8 = undefined;
    var out = sendfile.Writer.init(stream, io, &buf, 5000);
    out.immutable_files = true;

    var src = file.reader(io, &.{});
    try src.seekTo(offset);
    const n = try out.interface.sendFileAll(&src, .limited(length));
    if (n != length) return error.ShortRead;
    try out.interface.flush();
}
```

Use `.unlimited` to copy until EOF. `sendFileAll` requires a nonempty
output buffer, returns the actual file byte count and leaves flushing
to the caller. Pending headers are written first and excluded from the
count. A single `sendFile` call may make partial progress. The source's
`logicalPos()` tracks the bytes consumed, including buffered read-ahead.

## Transfer behavior

- The default is buffered copying. With `immutable_files = true` on
  Linux, the writer can use `sendfile` for positional or streaming file
  readers. Simple modes, unsupported paths and other operating systems
  use ordinary reads and timed socket writes. `direct_bytes` counts
  bytes transferred by `sendfile` over the lifetime of the writer.
- Give the writer exclusive access to the socket, including duplicate
  descriptors. Linux file transfers temporarily enable nonblocking mode
  and restore the original flags before returning. The writer masks
  SIGPIPE around the syscall on the calling thread. It falls back if
  that signal was already blocked or signal draining is unavailable.
- File data may remain queued in the kernel after `flush` or file close.
  Replace immutable files atomically. Leave direct transfer disabled for
  files that may be modified in place. Set `immutable_files` back to
  false before using the writer for mutable data.
- The timeout in milliseconds starts at the first socket drain or
  nonempty file transfer. Zero disables expiry. Set `out.timeout = null`
  after a successful flush to start a new budget. For an existing budget
  set `out.timeout` to an absolute `std.Io.Timeout` deadline.
- The writer checks cancellation and deadline between Linux transfers
  of up to 1 MiB. Backpressure uses a cancellable socket operation.
  A blocking storage operation can delay these checks. On
  `error.WriteFailed`, inspect `out.last_error` for `.timeout`,
  `.canceled` or `.io`. On `error.ReadFailed`, inspect the file reader.
  Discard a failed transfer instead of replaying a partially sent body.
- For protocol implementations, `Writer.trySendFile` explicitly opts
  into a direct immutable range after the initial drain. A null result
  declines the optimization. On a partial or zero count, resume at the
  updated position with a timed buffered write before retrying. Most
  callers can use `interface.sendFileAll` for automatic fallback.

## Development

```sh
zig build test
zig build test -Doptimize=safe
zig build check -Dtarget=aarch64-macos
zig build version -- get
```

`zig build version -- set MAJOR.MINOR.PATCH` uses the pinned
`zig-package-version` helper and the fields in `versions.zon`. It is a
development dependency. From a source checkout, see `bench/README.md`
for independent, byte-checked comparisons with `zig-http-bench`.
