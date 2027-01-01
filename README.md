# blackbox

blackbox: logging and tracing for Zig. Structured records with levels and typed fields, spans that
join a trace between services, a `std.log` backend, and sinks for text, JSON Lines, files that rotate, the
system's own log and OpenTelemetry; delivery at the call, or through queues a drain task renders. A
secret cannot reach a log (refused at compile time), no record is lost silently (dropped records
are counted and reported), and there is no thread-local context: a span or a producer is a value
handed where it is used. Built on aegis and almanac.

## Install

Requires Zig 0.17.1. Fetch with
`zig fetch --save "git+https://github.com/pedronaugusto/blackbox#v0.5.0"`, and take `blackbox`,
on aegis and almanac, in your `build.zig`:

```zig
const blackbox = b.dependency("blackbox", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("blackbox", blackbox.module("blackbox"));
```

Three sinks are modules of their own, made when a build asks for them, each by a function of
blackbox's `build.zig`, and what one needs is fetched on the first ask:

| Module | Made by | For | Fetches |
|---|---|---|---|
| `blackbox_jsonl` | `jsonl` | [JSON Lines](#json-lines) | [strand](https://github.com/pedronaugusto/strand) |
| `blackbox_otlp` | `otlp` | [an OpenTelemetry receiver](#otlp) | strand |
| `blackbox_chronicle` | `chronicle` | [a chronicle journal](#chronicle) | [chronicle](https://github.com/pedronaugusto/chronicle) and strand |

```zig
const jsonl = @import("blackbox").jsonl(blackbox) orelse return;
exe.root_module.addImport("blackbox_jsonl", jsonl);
```

A function returns null while a package it needs is not fetched yet: return from `build`, and Zig
fetches it and runs the build again. A program that asks for none fetches none. blackbox has
no build options.

## Status

Its first release is 0.1.0. [The design](docs/design.md) says how it is built.

## Usage

Records with typed fields, and a span written with its duration when it ends:

<!-- BEGIN GENERATED zig build docs -- records -->
```zig
const blackbox = @import("blackbox");

var text: blackbox.TextSink = .init(&out.writer, .{});
var logger: blackbox.Logger = try .init(gpa, &.{&text.sink}, .{ .level = .debug });
defer logger.deinit(io);

const log = logger.scoped(.http);
log.info(io, "listening", .{ .port = 8080, .tls = false });

var span = log.span(io, .info, "request", .{ .method = "GET", .path = "/index.html" });
span.debug(io, "cache", .{ .hit = true });
span.record(.{ .status = 200 });
span.end(io);
```
<!-- END GENERATED -->

A span joins the trace of the service that called, over W3C Trace Context's headers. A header that is missing
or malformed begins a new trace:

<!-- BEGIN GENERATED zig build docs -- joined -->
```zig
var span = log.spanUnder(io, .info, "request", .parse(traceparent, tracestate), .{});
defer span.end(io);

// For a request made within it: `traceparent`, and `tracestate` where it is not empty.
var header: [blackbox.TraceContext.header_len]u8 = undefined;
const outgoing = span.context();
const traceparent_out = try std.mem.print(&header, "{f}", .{outgoing});
```
<!-- END GENERATED -->

Levels by scope and by sink, changed at any time by any task: no call waits for a change, and one that is
off costs a load and a branch. `parse` reads them from text, and names the part it refuses:

<!-- BEGIN GENERATED zig build docs -- levels -->
```zig
var logger: blackbox.Logger = try .init(gpa, &.{ &console.sink, &file.sink }, .{});
defer logger.deinit(io);

// From a setting, at the start or while the program logs.
var scopes: [8]blackbox.Levels.Scope = undefined;
try logger.setLevels(try .parse("info,http=debug,db=off", &scopes, null));
// The first sink takes warnings and errors alone.
try logger.setSinkLevels(0, .{ .default = .warn });

const log = logger.scoped(.http);
if (log.enabled(.debug)) log.debug(io, "headers", .{ .bytes = 512 });
```
<!-- END GENERATED -->

A field may be a struct, a tagged union or a list, of anything a field may be, however deep to 16. JSON Lines
has them as objects and arrays, and the text sink writes an object flat:

<!-- BEGIN GENERATED zig build docs -- shapes -->
```zig
// … INFO  http: read request.method=GET request.port=443 tags=["a","b"]
log.info(io, "read", .{ .request = .{ .method = "GET", .port = 443 }, .tags = .{ "a", "b" } });
```
<!-- END GENERATED -->

Fields bound to a logger come first in every record made through it, and in the spans begun from it. It is a
value that holds them as they were given: a text among them is borrowed until its last use, and nothing is
encoded for a call whose level is off:

<!-- BEGIN GENERATED zig build docs -- bound -->
```zig
const request = logger.scoped(.http).with(.{ .request = id, .tenant = tenant });
request.info(io, "read", .{ .bytes = 512 });
request.warn(io, "slow", .{ .took_ms = 900 });
```
<!-- END GENERATED -->

A call's file and line, where the program gives them. They are part of what the compiler makes for the call,
so a record costs no more for them:

<!-- BEGIN GENERATED zig build docs -- place -->
```zig
// … WARN  http: slow took_ms=900 source=src/server.zig:42
log.at(@src()).warn(io, "slow", .{ .took_ms = 900 });
```
<!-- END GENERATED -->

`std.log` routed through the logger, so a library's records reach the same sinks (the program sets
`pub const std_options: std.Options = .{ .logFn = blackbox.std_log.logFn };`; std's `log_level` and
`log_scope_levels` are blackbox's compile-time floors too, and std's `log_level` is `info` in a release build,
so a program that keeps debug or trace records there sets it, as the example does). A sink never logs to
the logger that calls it, so one whose own code logs through `std.log`, as the chronicle sink's does, goes
with another logger than the one installed:

<!-- BEGIN GENERATED zig build docs -- std-log -->
```zig
const blackbox = @import("blackbox");

blackbox.std_log.install(&logger);
defer blackbox.std_log.uninstall();
std.log.scoped(.lib).info("opened {s}", .{"settings.json"});
```
<!-- END GENERATED -->

Queued delivery: `start` runs a drain on a task the logger owns, which renders what the shared
queue and each producer's ring hold, in time order with each ring's order kept. `deinit` ends it
once it has rendered what is queued:

<!-- BEGIN GENERATED zig build docs -- queued -->
```zig
const blackbox = @import("blackbox");

var text: blackbox.TextSink = .init(&out.writer, .{});
var logger: blackbox.Logger = try .init(gpa, &.{&text.sink}, .{ .delivery = .{ .queued = .{} } });
// Ends the drain, once it has rendered what is queued.
defer logger.deinit(io);
try logger.start(io);

// A task's own ring: no lock between it and the drain.
const producer = try logger.producer(io, gpa, .literal("64KiB"));
defer producer.release(io);
for (0..100) |i| producer.scoped(.worker).info(io, "step", .{ .i = i });
```
<!-- END GENERATED -->

`stop` ends the drain before `deinit`, to read what the sinks wrote or to flush one by hand; later
records render at the call. It ends even while other tasks go on logging: the drain finishes the turn
it is in, then renders what the queues hold at that moment. Under `.sync`, `start` does nothing, so
a program that picks delivery from its configuration calls it either way. A program that wants the
drain on a task of its own runs `Logger.drain` there and ends it before `deinit`.

A callsite that would flood the log is limited, and what the levels leave out can be kept for an error:

<!-- BEGIN GENERATED zig build docs -- limited -->
```zig
var logger: blackbox.Logger = try .init(gpa, &.{&text.sink}, .{
    // Each callsite's first ten records in a second at info and below, then one in a hundred. The next second's
    // first record comes after one that says how many were left out.
    .limit = .{ .first = 10, .then = 100 },
    // The last 256 KiB of debug records, written before the first record at err.
    .keep = .{ .level = .debug, .on = .err },
});
defer logger.deinit(io);
```
<!-- END GENERATED -->

`logger.writeKept(io)` writes the kept records at any other time. A release build's compile-time floor is info, so
there `std_options` lowers the floor of a scope whose debug records are to be kept.

What was logged last before a crash is what a queue or a sink had not written yet. `tail` holds the newest records
in memory for the program's own panic or fault handler:

<!-- BEGIN GENERATED zig build docs -- tail-option -->
```zig
// The newest 16 KiB of lines, debug records among them whatever the sinks are given.
var logger: blackbox.Logger = try .init(gpa, &.{&text.sink}, .{ .level = .info, .tail = .{ .level = .debug } });
defer logger.deinit(io);
```
<!-- END GENERATED -->

<!-- BEGIN GENERATED zig build docs -- tail -->
```zig
pub const panic = std.debug.FullPanic(panicked);

/// Writes the newest records, then what std writes of a panic.
fn panicked(message: []const u8, address: ?usize) noreturn {
    var buffer: [256]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(std.Options.debug_io, &buffer);
    if (in_a_crash) |logger| logger.tail(&stderr.interface) catch |err| switch (err) {
        error.WriteFailed => std.debug.defaultPanic(message, address),
    };
    stderr.interface.flush() catch |err| switch (err) {
        error.WriteFailed => std.debug.defaultPanic(message, address),
    };
    std.debug.defaultPanic(message, address);
}
```
<!-- END GENERATED -->

`Logger.tail` allocates nothing, takes no lock and waits for no thread, so a handler may call it wherever the program
stopped, in the middle of a log call too. It writes the text sink's lines, each of at most 1 KiB; a longer record is
cut there alone and goes whole to the sinks. It has the records of every thread and producer, those a full queue
dropped among them, and not the one a crash interrupts while it is being encoded. A call below the logger's level and
at the tail's or above is encoded for the tail alone; one below both costs the one comparison it did.

An error's trace is a field as well. A sink writes its addresses, or, with `.symbols = true` in its options, the
file, line and function at each:

<!-- BEGIN GENERATED zig build docs -- failed -->
```zig
work() catch |err| log.err(io, "failed", .{ .@"error" = err, .stack = blackbox.Stack.ofError(@errorReturnTrace()) });
```
<!-- END GENERATED -->

### Columns and names

`TextSink`'s `columns` says what a line holds, in order. `.clock` is the time of day alone, and `.priority`
writes the `<6>` journald reads a service's levels from:

<!-- BEGIN GENERATED zig build docs -- columns -->
```zig
var console: blackbox.TextSink = .init(&stderr.interface, .{ .columns = &.{ .clock, .level, .message, .fields } });
var journal: blackbox.TextSink = .init(&stdout.interface, .{ .columns = &.{ .priority, .scope, .message, .fields } });
```
<!-- END GENERATED -->

`JsonlSink`'s `names` are those of a record's own members, and null leaves one out:
`.names = .{ .level = "severity", .msg = "message" }`. Any other shape is a [`Sink`](src/Sink.zig) of the
program's own.

### The system's log

`JournaldSink` writes to systemd's journal, each field of a record as a field of the entry, so
`journalctl SCOPE=http STATUS=500` finds it. `SyslogSink` writes to this machine's syslog daemon, or to one over UDP
(`.to = .{ .udp = address }`). `EventLogSink` writes to the Windows event log; its
[source](src/sink/event_log.zig) is registered once for a machine. Each is in every build, and its `open` says where the
system has no such log:

<!-- BEGIN GENERATED zig build docs -- system -->
```zig
var journal: ?blackbox.JournaldSink = blackbox.JournaldSink.open(io, gpa, .{ .identifier = "shop" }) catch |err| switch (err) {
    // No systemd here: the console has the records.
    error.NoReceiver, error.Unsupported => null,
    else => |e| return e,
};
defer if (journal) |*j| j.deinit();
var logger: blackbox.Logger = try .init(gpa, &.{if (journal) |*j| &j.sink else &console.sink}, .{});
defer logger.deinit(io);
logger.scoped(.http).info(io, "answered", .{ .status = 200, .path = "/index.html" });
```
<!-- END GENERATED -->

A record the log would not take is counted as a sink's failure (`Logger.sinkStatus`), after the call waited `patience`
for a log that is behind.

### Files

`TextSink.open` and `JsonlSink.open` append to a file, at its end as it is each time and under its advisory
lock where one can be had, so several programs may append to one. A file whose last line is unfinished when it
is opened, after a crash, gets a line break before the first record. `rotation` changes the file for a new one
at a size, a period or both:

<!-- BEGIN GENERATED zig build docs -- rotated -->
```zig
var buffer: [4096]u8 = undefined;
var text: blackbox.TextSink = try .open(io, logs, "app.log", &buffer, .{
    .rotation = .{ .size = .literal("64MiB"), .every = .literal("24h"), .keep = 7 },
});
defer text.deinit(io);
```
<!-- END GENERATED -->

The records always go to `app.log`; an old file is `app.log.0000000042`, numbered in order. No line is cut or
lost at the change, also when the program ends in the middle of it, the new file has the old one's permissions,
and only a file with such a name is ever deleted. Where the change fails the sink writes on in the file it has (`rotationFailure`). `reopen` is for a
file another program renames, as logrotate does.

### JSON Lines

`blackbox_jsonl` (made by `jsonl` in blackbox's `build.zig`, over strand) writes each record as one
JSON object on one line, in the shape Go's `slog` JSON handler writes: `time`, `level`, `scope`,
`msg`, the fields as members, then `trace` and `span`. Whatever bytes a field holds, the line is
JSON (bytes that are not UTF-8 become U+FFFD), and a text the record's limit cut ends in `…`. A field
named as a member the record has already is written with a number after its name (`level_2`). The
sink writes to any `*std.Io.Writer`, or appends to a [file](#files), with `rotation` or with `reopen` for
logrotate's rename-and-signal convention.
`flush` hands on what the sink holds and returns the write's error; `deinit` writes what is left and
closes the file (`closeFailure` says why, where it could not be written), and a record that comes after
fails and is counted:

<!-- BEGIN GENERATED zig build docs -- jsonl -->
```zig
const blackbox = @import("blackbox");
const blackbox_jsonl = @import("blackbox_jsonl");

var buffer: [4096]u8 = undefined;
var json: blackbox_jsonl.JsonlSink = try .open(io, logs, "app.jsonl", &buffer, .{});
// Declared before the logger, so it closes the file after the logger's last record.
defer json.deinit(io);
var logger: blackbox.Logger = try .init(gpa, &.{&json.sink}, .{});
defer logger.deinit(io);

const log = logger.scoped(.http);
// {"time":"…","level":"INFO","scope":"http","msg":"answered","status":200,"path":"/index.html"}
log.info(io, "answered", .{ .status = 200, .path = "/index.html" });

// After logrotate renamed the file: the next record opens app.jsonl again.
json.reopen();
log.info(io, "rotated", .{});

// A write the file refuses is an error here; `deinit` returns none.
try json.flush(io);
```
<!-- END GENERATED -->

### OTLP

`blackbox_otlp` (made by `otlp` in blackbox's `build.zig`, over strand) sends records and the spans that ended to
an OpenTelemetry receiver, as the JSON form of OTLP over HTTP. It has no HTTP client: a function of the
program's makes the request, with the address, the credentials and the timeout the program has.

<!-- BEGIN GENERATED zig build docs -- otlp-send -->
```zig
const blackbox_otlp = @import("blackbox_otlp");

/// Posts one batch. It does not log to the sink's logger: each batch would make the next.
fn send(context: *anyopaque, io: std.Io, request: blackbox_otlp.Request) std.Io.Cancelable!blackbox_otlp.Answer {
    const receiver: *Receiver = @ptrCast(@alignCast(context));
    const status = receiver.post(io, request.path(), blackbox_otlp.Request.content_type, request.bytes) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        // No answer: the batch goes again.
        else => return .{ .status = null },
    };
    return .{ .status = status };
}
```
<!-- END GENERATED -->

The sink takes it, with what it needs, and is a sink like another:

<!-- BEGIN GENERATED zig build docs -- otlp -->
```zig
const blackbox = @import("blackbox");

var sink: blackbox_otlp.OtlpSink = try .init(gpa, .{ .context = receiver, .send = send }, .{ .service = "shop" });
defer sink.deinit(io);
try sink.start(io);
var logger: blackbox.Logger = try .init(gpa, &.{&sink.sink}, .{});
defer logger.deinit(io);

var span = logger.scoped(.http).span(io, .info, "request", .{});
defer span.end(io);
span.kind = .server;
work() catch |err| span.fail(err);
```
<!-- END GENERATED -->

A record is written into a buffer and the call goes on. Batches go half full or five seconds old, and again while
the receiver is busy or gone, for a minute. The three buffers are all the memory there is: once one is full, the
newest records are dropped and counted (`sink.status(io)`). `deinit` sends what is left, for at most
`stop_within`.

### chronicle

`blackbox_chronicle` (made by `chronicle` in blackbox's `build.zig`, over chronicle and strand)
appends each record to a chronicle journal of `chronicle.Raw` events: the object the JSON Lines sink
writes for it, at the record's time in milliseconds. The records a turn of the drain renders go in
one `appendAll`, so a journal that syncs on every append pays one sync a turn; a record delivered at
the call is appended before the call returns. The journal is the caller's, opened before the logger
and closed after it:

<!-- BEGIN GENERATED zig build docs -- chronicle -->
```zig
const blackbox = @import("blackbox");
const blackbox_chronicle = @import("blackbox_chronicle");

const journal = try blackbox_chronicle.Journal.open(gpa, io, path, .{ .sync = .on_segment });
defer journal.deinit(io);
var sink: blackbox_chronicle.ChronicleSink = .init(gpa, journal, .{});
defer sink.deinit();
var logger: blackbox.Logger = try .init(gpa, &.{&sink.sink}, .{ .delivery = .{ .queued = .{} } });
// Ends the drain, once it has appended what is queued.
defer logger.deinit(io);
try logger.start(io);

const log = logger.scoped(.jobs);
for (0..10) |n| log.info(io, "ran", .{ .n = n });
```
<!-- END GENERATED -->

A failed append loses its batch, and a record longer than the journal takes is lost alone: the records
are counted (`lostRecords`), the cause kept (`appendFailure`), and the sink's failure counted by the
logger (`Logger.sinkStatus`). The sink's two are read while nothing logs to it; the logger's at any time.

## Scope

- It reads and writes the headers of W3C Trace Context, and no other tracing system's.
- It keeps no metrics: a count or a timing is a field of a record.
- It samples no trace of its own: a limit counts a callsite's records, and a span under another service's has
  that one's sampling.
- It compresses no old file and sends none away.
- It sends syslog over no TCP and no TLS, and has no sink for macOS's unified log.
- It reads no log back, and no environment: the text sink's colour is the caller's to choose.
- It does not build for 32-bit x86.

## Testing

Development runs through bay. `bay test` runs the suite and the examples above, `bay lint` the source
checks. Delivery is tested under shakedown's simulated schedules, where every record is rendered once per
sink or counted as dropped, in each task's order, wherever the drain stops, and again on real threads.
The encoder and the sinks are tested on generated values, whatever bytes a field holds, a program with
scope floors of its own is run, and each way to log a secret is compiled to be refused.

[CI](.github/workflows/ci.yml) runs the suite on Linux, macOS and Windows for every change. The release
and nightly runs add the optimized modes, and the nightly one more systems and the fuzzer over the
generated values. `bay hardened-tsan` runs the suite under ThreadSanitizer.

## Stability

blackbox is 0.x and tracks Zig 0.17.x. A breaking change comes only in a minor release (0.1 to
0.2), with a CHANGELOG entry saying what changed and what to write instead; a patch release
never breaks.

## Licence

MIT.
