# Design

blackbox is logging and tracing for Zig: structured records with levels and typed fields, spans, a
`std.log` backend, and sinks, delivered at the call or through queues a drain task renders. This describes
the implementation in this repository; change it with the code.

## Scope

In: levels (`trace`, `debug`, `info`, `warn`, `err`), scopes as enum literals, a compile-time floor per
scope and a run-time level per logger; typed fields from an anonymous struct (integers, floats,
booleans, enums, errors, strings, optionals, aegis scalars, almanac's values, any type with `format`);
spans with W3C Trace Context's id shapes (a 128-bit trace id, a 64-bit span id); a `std.log` backend;
sinks for text (logfmt's shape), JSON Lines and a chronicle journal; delivery at the call or queued.

Out, by decision:

- Trace context propagation (`traceparent`) and OTLP export: no consumer yet; the ids already have
  their shapes, so each adds as a sink or a header without reshaping.
- Metrics: counters and histograms are an aggregation engine, not records.
- Sampling and rate limiting: levels and scopes filter.
- Rotation by size or time: chronicle is the family's rotated log; a JSON Lines file sink reopens its
  path after an external rotation.
- Querying logs: chronicle's indexes and probe.

## Records

**A callsite is made once, at compile time.** Each `log.info(io, "message", fields)` instantiates a
static `Site`, its level, scope and message, and an encoder generated for the field struct's type. A
record is the site's pointer, a wall-clock timestamp, the span ids and the fields, each the address of its
name, its kind and its value in a small binary form; strings and `format` output are copied in, cut past
`max_record` (16 KiB) and marked as cut, and a field that does not fit even so is left out. Nothing else is
formatted to text at the call when queued, and a record is encoded once however many sinks render it. A
record below its scope's floor is not compiled; the floors are std's own (`std_options.log_level`,
`log_scope_levels`), with std's `debug` admitting `trace`. A span is a value that carries its scope, so a
record logged through one is held to that scope's floor at run time, and not compiled below the lowest
floor of all.

**A field's `format` does not log.** It runs as the record is written, with the logger locked, so one that
logged to the same logger would wait for its own call, and a slow one holds up every other caller. One that
fails for a reason of its own costs the rest of its text: what it wrote is kept, marked as cut.

**A sink does not log either**, for the same reason: it runs under its own lock. A call from within a sink
cannot be told from another task's, since a task has no name an `Io` gives and a thread is not one, so the
rule is the sink's to keep. chronicle logs through `std.log` inside an append, so a logger with the
chronicle sink is not the one `std.log` is routed to.

**Clocks.** `Record.at` is the wall clock as almanac's `Timestamp`. A span's duration is measured on the
monotonic clock, so a wall-clock step never makes it wrong or negative.

**No thread-local context.** A span or a producer is a value passed where it is used. Under an evented
`Io` a task resumes on any thread, so a thread-local current span would be wrong there.

## Delivery

`.sync` renders a record to each sink at the call, each sink behind its own lock through the call's
`Io`. `.queued` copies the encoded record into a bounded queue and returns; a drain renders queued
records to the sinks.

- **The drain's task** is the logger's own: `start` makes it, once the logger is where it stays, and
  `stop` or `deinit` cancels and joins it, so no order of returns frees a logger under its drain. A
  program that wants the task to itself runs `drain` with `io.concurrent` and ends it before `deinit`,
  which asserts that it did. Under `.sync`, `start` does nothing.
- **The shared queue** is a ring under a lock taken through the `Io`, with a condition the drain waits on
  when it is empty and a producer when it is full. It holds twice `max_record` at least, as a producer's
  ring does, so an empty one has room for any record wherever its end falls. A full queue blocks the
  caller, a cancel of it waiting until the call returns, or drops the record, by option; drops are
  counted, and the drain's next turn writes how many as a record of their own, so a gap says so.
- **A producer's own ring** (`logger.producer`) is single-producer and lock-free; the task that made it
  logs through it and passes it where it goes. The drain merges the rings and the shared queue by
  timestamp each turn, so each producer's order is kept. `release` renders what is queued, as `flush` does,
  and returns with the ring freed: a ring may come from an arena its task ends with.
- **When no drain runs**, before `drain` starts and after it returns, a queued call renders at the call:
  the drain publishes its state in an atomic every queued call reads, so a call never waits for a drain
  that is not coming and nothing is stranded at exit. A call that finds no drain renders what the queues
  still hold first, then its own record, so nothing comes out of order.
- **Sinks are flushed after each batch:** after a drain turn that rendered anything, after a record
  rendered at the call, and by `Logger.flush`. A flush that fails is reported to the other sinks, which
  are flushed again, so nothing waits in a sink when the logger is freed. The chronicle sink appends a
  turn's records in one batch, one sync for the turn; one the journal refuses for a record of it goes in
  halves, so that record alone is lost.

A log call never fails: a sink's failure is counted, its first error kept (`Logger.sinkStatus`), written as a
record to the other sinks, and the sink is tried again at the next record. A log call protects its write from
cancellation, so a canceled task never leaves half a line. A failed write leaves none either: a line goes
into the writer's buffer whole or not at all, and one longer than the buffer that breaks off is ended
before the next (`Lines`). `drain` sees a cancel between turns, records
waiting or not, then takes one last turn, which marks it stopped as it takes the records. So it ends within
two turns, each of no more than the queues held as it began, however much other tasks go on logging.

A record's JSON gives each member's name once, a repeated one with a number after it, since a reader keeps
one of two alike and chronicle refuses the event. The names of one call's fields differ already, so what
repeats is a field named as the record's own member, or one a span was given twice; both are kept.

The JSON Lines sink's file is open, failed or closed, one state. A failed open is tried again at each
record; `deinit` closes for good, so a record that comes late fails and is counted, and never opens a
file nobody would close. `flush` is where a program reads a write's error. Each hand-off takes the
file's advisory lock, looks up its end and writes there, since `std.Io` opens no file in append mode: three
calls more a flush, and no sink of the file, another process's included, writes over another's. Where no
lock can be had, on a system or a mount without them, the record is written at the end all the same.
The first hand-off to a file that was not empty when it was opened reads its last byte, under the same lock,
and writes a line break before the record where that line is unfinished: a program that ended part way
through a write costs its own record, never the next one's. Such a file is opened to be read as well; one
that may only be written gets the line break whatever its last line, which can leave an empty line and
never joins two.

## Modules

`blackbox` depends on aegis and almanac alone, so the toolchain may log through it. `blackbox_jsonl`
(the JSON Lines sink, over strand) and `blackbox_chronicle` (the chronicle sink, over chronicle and
`blackbox_jsonl`) are each made by a function of blackbox's `build.zig` (`jsonl`, `chronicle`), on the
first ask and kept with the instance. strand and chronicle are lazy dependencies those functions alone
ask for, so a program on `blackbox` alone fetches neither. The build takes no options: every project
reaching blackbox builds the same one. The `std.log` backend is reached through one atomic
pointer the program sets with `install`; before it, a record goes to std's default log and is counted.
`uninstall` waits for the calls that hold the logger, on whatever thread, so the logger can be freed next.

## Safety

The field encoder refuses, at compile time, aegis's `Secret(T)` and `SecretBytes` and any type holding
them, naming the field's path: a secret reaches a log only through `declassify`. Strings are written
escaped, so a field cannot forge a line. Ids are `aegis.id.NonZero`, drawn from the `Io`'s random source (zero, which Trace Context reserves, is drawn again). A
span ended twice is `aegis.assert.invariant` in every build. `blackbox.lint_rules` replaces
`std.log.defaultLog` with blackbox's `logFn` in a program that imports it.

## Proof

Under shakedown's simulation, every schedule to a bound, and under real threads: every record is rendered
exactly once per sink or counted as dropped, in each task's order, with the drain stopping anywhere, and
none stranded or reordered when it stops beside a call or as it starts; a drain stopped while a task logs
without end takes at most two more turns; freeing a logger renders what was queued first.
The encoder round trips every field kind and cuts texts to prefixes at any limit; whatever
bytes a field holds, the text and JSON Lines sinks write one line, and strand reads the JSON back with
numbers and texts as written. The chronicle sink appends a turn as one batch, counts a journal's
refusal, and loses a record refused for its own sake alone, appending the rest of its batch in halves.
