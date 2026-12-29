//! blackbox_otlp, which `otlp` in blackbox's build.zig makes: the OTLP sink. Records and the spans that ended go
//! to an OpenTelemetry receiver, in batches, as the JSON form of OTLP over HTTP. The sink writes each request's
//! body and says when to send it; a function of the program's sends it, with the HTTP client, the address, the
//! credentials and the timeout the program has.
//!
//! Memory is bounded: three buffers of `Options.batch_bytes`, taken by `init`, one filling with log records, one
//! with spans, one being sent. A record is written into its buffer and nothing else happens at the call, so a
//! receiver that is slow or gone holds up no task that logs. A batch goes once it is half full or
//! `Options.every` old. One the receiver could not take (408, 429, 502, 503, 504, as the specification lists them, or
//! no answer at all) is sent again, later each time and never before the receiver asked, until `Options.give_up`;
//! any other refusal would be repeated, so its batch is dropped at once. While one is being sent the others fill,
//! and a record that finds its buffer full is dropped: the newest, counted by `status` and as the sink's failure
//! (`Logger.sinkStatus`).
const std = @import("std");
const aegis = @import("aegis");
const blackbox = @import("blackbox");
const body = @import("otlp/body.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Record = blackbox.Record;
const Records = blackbox.Logger.Records;
const Sink = blackbox.Sink;
const Monotonic = blackbox.Span.Monotonic;
const Span = blackbox.Span.Duration;

pub const Signal = body.Signal;
pub const Attribute = body.Attribute;

/// A request to send: a POST of `bytes`.
pub const Request = struct {
    signal: Signal,
    /// The body, there until the call returns.
    bytes: []const u8,

    /// Its `Content-Type`.
    pub const content_type = "application/json";

    /// Where it goes, after the receiver's address, as the specification has it by default.
    pub fn path(request: Request) []const u8 {
        return switch (request.signal) {
            .logs => "/v1/logs",
            .traces => "/v1/traces",
        };
    }
};

/// What came of a request.
pub const Answer = struct {
    /// The response's status; null when there was none: no connection, or none in time.
    status: ?u16,
    /// The response's `Retry-After`, where it gave one in seconds.
    retry_after: ?aegis.units.Duration(.second, u32) = null,

    const Verdict = enum { taken, later, refused };

    fn verdict(answer: Answer) Verdict {
        return switch (answer.status orelse return .later) {
            200...299 => .taken,
            408, 429, 502, 503, 504 => .later,
            else => .refused,
        };
    }
};

/// The function that sends, and what it needs. It is called from the sink's one task, never twice at a time, and
/// returns in a time of its own choosing: while it waits, nothing else is sent. It does not log to the sink's
/// logger, since each batch would then make the next. Canceled, by `OtlpSink.stop` out of time, it returns.
pub const Sender = struct {
    context: *anyopaque,
    send: *const fn (context: *anyopaque, io: Io, request: Request) Io.Cancelable!Answer,
};

/// What the sink has done.
pub const Status = struct {
    /// Records and spans the receiver took. One that took a batch in part says so in its response, which the
    /// sink does not read.
    sent: Records,
    /// Those lost: to a full buffer, to a receiver that refused them or was gone too long, or still there when
    /// `stop` ran out of time.
    dropped: Records,
    /// Those not sent yet.
    waiting: Records,
    /// What the last request that failed got, until one is taken.
    failure: ?Answer,
};

/// Sends records and spans to an OpenTelemetry receiver, in batches, through
/// a function of the program's.
pub const OtlpSink = struct {
    sink: Sink = .{ .vtable = &vtable },
    gpa: Allocator,
    sender: Sender,
    options: Options,
    /// Each signal's body up to its first group, which every batch begins with.
    heads: std.EnumArray(Signal, []const u8),
    state: aegis.BlockingGuarded(State),
    /// The task waits on it for a batch to send, or for a time to send one again.
    due: aegis.Condition = .init(),
    /// `stop` waits on it for the task's end.
    over: aegis.Condition = .init(),
    task: ?Io.Future(void) = null,

    /// What the sink says of the program, how much it holds and when it sends.
    pub const Options = struct {
        /// The program's name: the resource's `service.name`.
        service: []const u8,
        /// What else to say of the program: `service.version`, `deployment.environment.name`.
        attributes: []const Attribute = &.{},
        /// The longest body, and the size of each of the three buffers. A record longer than one is dropped.
        batch_bytes: aegis.units.Bytes(usize) = .literal("512KiB"),
        /// How long a record waits at most before its batch is sent, when nothing was to be sent again.
        every: Time = .literal("5s"),
        /// The wait before a batch is sent again, doubled each time up to `retry_most`. Half of each wait is
        /// drawn at random, so programs that lost one receiver do not all come back at once.
        retry_first: Time = .literal("1s"),
        retry_most: Time = .literal("30s"),
        /// How long after it was first sent a batch may be sent again.
        give_up: Time = .literal("60s"),
        /// How long `stop` waits for what is left to be sent.
        stop_within: Time = .literal("5s"),
        /// Whether spans go of a trace that the service it came from did not sample (`Record.sampled`).
        unsampled: bool = false,
        /// Whether a stack trace goes as files, lines and functions, as `TextSink`'s option says; else as
        /// addresses.
        symbols: bool = false,

        /// A wait, in milliseconds.
        pub const Time = aegis.units.Duration(.millisecond, u32);
    };

    /// Why `init` made nothing: no memory, or `Options.batch_bytes` does not hold what every body begins and ends
    /// with.
    pub const InitError = Allocator.Error || error{BatchTooSmall};

    const Batch = struct {
        bytes: []u8,
        /// How much of `bytes` is written, the head included.
        used: usize,
        records: u64 = 0,
        /// The open group's scope; the program's, a scope's name.
        scope: []const u8 = "",
        /// When its first record came.
        since: Monotonic = .fromRaw(0),
        /// It is half full, or a record found no room in it.
        full: bool = false,
    };

    const State = struct {
        batches: std.EnumArray(Signal, Batch),
        /// The third buffer, while no batch is being sent.
        spare: []u8,
        /// How many records the batch being sent has.
        sending: u64 = 0,
        sent: u64 = 0,
        dropped: u64 = 0,
        failure: ?Answer = null,
        stopping: bool = false,
        ended: bool = false,
    };

    /// A batch taken to be sent; `bytes` is the buffer to give back.
    const Job = struct { signal: Signal, bytes: []u8, len: usize, records: u64 };

    const vtable: Sink.VTable = .{ .write = write, .flush = flush };

    /// A sink that sends through `sender` once it is started. What `options` point at is copied.
    pub fn init(gpa: Allocator, sender: Sender, options: Options) InitError!OtlpSink {
        aegis.assert.invariant(options.retry_first.isPositive(), "blackbox: a wait before sending again is longer than none");
        const logs = try headOf(gpa, .logs, options);
        errdefer gpa.free(logs);
        const traces = try headOf(gpa, .traces, options);
        errdefer gpa.free(traces);
        if (options.batch_bytes.compare(.fromRaw(@max(logs.len, traces.len) + body.tail.len)) == .lt) return error.BatchTooSmall;
        const size = options.batch_bytes.raw();
        const first = try gpa.alloc(u8, size);
        errdefer gpa.free(first);
        const second = try gpa.alloc(u8, size);
        errdefer gpa.free(second);
        const third = try gpa.alloc(u8, size);
        // `service` and `attributes` are in the heads, and not looked at again.
        var kept = options;
        kept.service = "";
        kept.attributes = &.{};
        return .{
            .gpa = gpa,
            .sender = sender,
            .options = kept,
            .heads = .init(.{ .logs = logs, .traces = traces }),
            .state = .init(.{
                .batches = .init(.{ .logs = begun(first, logs), .traces = begun(second, traces) }),
                .spare = third,
            }),
        };
    }

    fn headOf(gpa: Allocator, signal: Signal, options: Options) Allocator.Error![]const u8 {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        body.head(&out.writer, signal, options.service, options.attributes) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
        };
        return out.toOwnedSlice();
    }

    /// An empty batch in `bytes`, which are longer than `head`.
    fn begun(bytes: []u8, head: []const u8) Batch {
        @memcpy(bytes[0..head.len], head);
        return .{ .bytes = bytes, .used = head.len };
    }

    /// Starts the task that sends. The sink does not move after it. Called once, before or after the logger is
    /// made. With `error.ConcurrencyUnavailable` nothing is sent, and each record past the buffers is dropped.
    pub fn start(self: *OtlpSink, io: Io) Io.ConcurrentError!void {
        aegis.assert.invariant(self.task == null, "blackbox: an OTLP sink is started once");
        self.task = try io.concurrent(run, .{ self, io });
    }

    /// Sends what is left, each batch once, then ends the task: within `Options.stop_within`, past which the
    /// sender is canceled and what was not sent is dropped. A record written after it is dropped too, so the
    /// logger is flushed or gone by then. Does nothing when the sink was not started, or is stopped.
    pub fn stop(self: *OtlpSink, io: Io) void {
        const task = if (self.task) |*task| task else return;
        const ended = ended: {
            var state = self.state.acquireUncancelable(io);
            defer state.deinit(io);
            state.value().stopping = true;
            self.due.broadcast(io);
            const deadline = after(monotonic(io), self.options.stop_within);
            break :ended while (!state.value().ended) {
                state.waitUncancelable(&self.over, io, .{ .deadline = deadline.toIoTimestamp() }) catch |err| switch (err) {
                    error.Timeout => break false,
                    error.WaiterLimit => aegis.assert.never("blackbox: `stop` is the one that waits for the sink's task to end"),
                };
            } else true;
        };
        // Out of time, the sender is canceled; what it did not send is counted as dropped, by the task or below.
        if (ended) task.await(io) else task.cancel(io);
        self.task = null;
        var state = self.state.acquireUncancelable(io);
        defer state.deinit(io);
        const s = state.value();
        for (std.enums.values(Signal)) |signal| {
            const batch = s.batches.getPtr(signal);
            s.dropped += batch.records;
            batch.* = begun(batch.bytes, self.heads.get(signal));
        }
    }

    /// Stops, then frees. The logger over the sink is gone.
    pub fn deinit(self: *OtlpSink, io: Io) void {
        self.stop(io);
        const s = self.state.teardown();
        for (std.enums.values(Signal)) |signal| {
            self.gpa.free(s.batches.get(signal).bytes);
            self.gpa.free(self.heads.get(signal));
        }
        self.gpa.free(s.spare);
        self.* = undefined;
    }

    /// What was sent, lost and kept so far.
    pub fn status(self: *OtlpSink, io: Io) Status {
        var state = self.state.acquireUncancelable(io);
        defer state.deinit(io);
        const s = state.value();
        return .{
            .sent = .fromRaw(s.sent),
            .dropped = .fromRaw(s.dropped),
            .waiting = .fromRaw(s.batches.get(.logs).records + s.batches.get(.traces).records + s.sending),
            .failure = s.failure,
        };
    }

    /// Nothing: a batch goes when it is due, and a logger that flushes at every call would send every record alone.
    fn flush(sink: *Sink, io: Io) Sink.WriteError!void {
        _ = sink;
        _ = io;
    }

    fn write(sink: *Sink, io: Io, record: *const Record) Sink.WriteError!void {
        const self: *OtlpSink = @alignCast(@fieldParentPtr("sink", sink));
        const signal: Signal = if (isSpan(record)) .traces else .logs;
        if (signal == .traces and !record.sampled and !self.options.unsampled) return;
        var state = self.state.acquireUncancelable(io);
        defer state.deinit(io);
        const s = state.value();
        const batch = s.batches.getPtr(signal);
        const was_full = batch.full;
        const written: Io.Writer.Error!void = if (s.stopping) error.WriteFailed else append(batch, signal, record, self.options.symbols);
        if (written) |_| {
            if (batch.records == 0) batch.since = monotonic(io);
            batch.records += 1;
            batch.full = batch.used >= batch.bytes.len / 2;
        } else |err| {
            s.dropped += 1;
            batch.full = batch.records > 0;
            if (batch.full and !was_full) self.due.signal(io);
            return err;
        }
        // The first record sets the time the task waits for.
        if (batch.records == 1 or (batch.full and !was_full)) self.due.signal(io);
    }

    fn isSpan(record: *const Record) bool {
        return record.ended != null and record.trace != null and record.span != null;
    }

    /// Writes `record` at the batch's end; with no room for it and what ends a body, nothing.
    fn append(batch: *Batch, signal: Signal, record: *const Record, symbols: bool) Io.Writer.Error!void {
        var w: Io.Writer = .fixed(batch.bytes[0 .. batch.bytes.len - body.tail.len]);
        w.end = batch.used;
        if (batch.records > 0 and std.mem.eql(u8, batch.scope, record.scope)) {
            try w.writeByte(',');
        } else {
            if (batch.records > 0) try w.writeAll("]},");
            try body.group(&w, signal, record.scope);
        }
        switch (signal) {
            .logs => try body.log(&w, record, symbols),
            .traces => try body.span(&w, record, record.ended.?, record.trace.?, record.span.?, symbols),
        }
        batch.used = w.end;
        batch.scope = record.scope;
    }

    /// The task: a batch at a time, until `stop`.
    fn run(self: *OtlpSink, io: Io) void {
        while (true) {
            const taken = self.next(io) catch |err| switch (err) {
                // `stop` is out of time, and counts what is left as dropped.
                error.Canceled => null,
            };
            const job = taken orelse break;
            const sent = self.deliver(io, job);
            var state = self.state.acquireUncancelable(io);
            defer state.deinit(io);
            const s = state.value();
            s.spare = job.bytes;
            s.sending = 0;
            const done = sent catch |err| switch (err) {
                error.Canceled => {
                    s.dropped += job.records;
                    break;
                },
            };
            if (done) s.sent += job.records else s.dropped += job.records;
        }
        var state = self.state.acquireUncancelable(io);
        defer state.deinit(io);
        state.value().ended = true;
        self.over.broadcast(io);
    }

    /// The batch that has waited longest of those due, once there is one; null when `stop` was called and none
    /// is left.
    fn next(self: *OtlpSink, io: Io) Io.Cancelable!?Job {
        var state = self.state.acquireUncancelable(io);
        defer state.deinit(io);
        while (true) {
            const s = state.value();
            const now = monotonic(io);
            var oldest: ?Signal = null;
            var earliest: ?Monotonic = null;
            for (std.enums.values(Signal)) |signal| {
                const batch = s.batches.getPtr(signal);
                if (batch.records == 0) continue;
                const at = after(batch.since, self.options.every);
                if (s.stopping or batch.full or at.compare(now) != .gt) {
                    if (oldest == null or batch.since.compare(s.batches.get(oldest.?).since) == .lt) oldest = signal;
                } else if (earliest == null or at.compare(earliest.?) == .lt) earliest = at;
            }
            if (oldest) |signal| return self.take(s, signal);
            if (s.stopping) return null;
            try self.sleep(&state, io, earliest);
        }
    }

    /// Ends the body of `signal`'s batch and puts an empty one in its place.
    fn take(self: *OtlpSink, s: *State, signal: Signal) Job {
        const batch = s.batches.getPtr(signal);
        @memcpy(batch.bytes[batch.used..][0..body.tail.len], body.tail);
        const job: Job = .{ .signal = signal, .bytes = batch.bytes, .len = batch.used + body.tail.len, .records = batch.records };
        batch.* = begun(s.spare, self.heads.get(signal));
        s.spare = &.{};
        s.sending = job.records;
        return job;
    }

    /// Whether the receiver took the batch, sent again as long as it may be.
    fn deliver(self: *OtlpSink, io: Io, job: Job) Io.Cancelable!bool {
        const end = after(monotonic(io), self.options.give_up);
        var wait = self.options.retry_first;
        while (true) {
            // Looked at before it is sent: a batch waiting when `stop` is called is sent once more.
            const last = self.isStopping(io);
            const answer = try self.sender.send(self.sender.context, io, .{ .signal = job.signal, .bytes = job.bytes[0..job.len] });
            const verdict = answer.verdict();
            {
                var state = self.state.acquireUncancelable(io);
                defer state.deinit(io);
                state.value().failure = if (verdict == .taken) null else answer;
            }
            switch (verdict) {
                .taken => return true,
                .refused => return false,
                .later => {},
            }
            if (last) return false;
            var pause = drawn(io, wait);
            if (answer.retry_after) |asked| {
                const least = asked.convert(.nanosecond, i96, .exact);
                if (pause.compare(least) == .lt) pause = least;
            }
            const at = monotonic(io).saturatingAdd(pause);
            if (at.compare(end) == .gt) return false;
            try self.pauseUntil(io, at);
            wait = wait.saturatingAdd(wait);
            if (wait.compare(self.options.retry_most) == .gt) wait = self.options.retry_most;
        }
    }

    fn isStopping(self: *OtlpSink, io: Io) bool {
        var state = self.state.acquireUncancelable(io);
        defer state.deinit(io);
        return state.value().stopping;
    }

    /// Waits until `at`, or until `stop` is called.
    fn pauseUntil(self: *OtlpSink, io: Io, at: Monotonic) Io.Cancelable!void {
        var state = self.state.acquireUncancelable(io);
        defer state.deinit(io);
        while (!state.value().stopping and monotonic(io).compare(at) == .lt) try self.sleep(&state, io, at);
    }

    /// Waits on `due`, until `at` when there is one.
    fn sleep(self: *OtlpSink, state: *aegis.BlockingGuarded(State).Guard, io: Io, at: ?Monotonic) Io.Cancelable!void {
        const timeout: Io.Timeout = if (at) |deadline| .{ .deadline = deadline.toIoTimestamp() } else .none;
        state.wait(&self.due, io, timeout) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Timeout => {},
            error.WaiterLimit => aegis.assert.never("blackbox: the sink's one task is the one that waits for a batch"),
        };
    }

    /// Half of `wait`, and as much of the other half as is drawn.
    fn drawn(io: Io, wait: Options.Time) Span {
        var seed: [8]u8 = undefined;
        io.random(&seed);
        const whole = wait.convert(.nanosecond, u64, .exact).raw();
        const half = whole / 2;
        return .fromRaw(half + std.mem.readInt(u64, &seed, .little) % (whole - half + 1));
    }

    fn after(at: Monotonic, wait: Options.Time) Monotonic {
        return at.saturatingAdd(wait.convert(.nanosecond, i96, .exact));
    }

    fn monotonic(io: Io) Monotonic {
        return Monotonic.fromTimestamp(Io.Clock.awake.now(io), .exact);
    }
};
