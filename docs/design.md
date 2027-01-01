# Design

blackbox is logging and tracing for Zig: structured records with levels and typed fields, spans, a
`std.log` backend, and sinks, delivered at the call or through queues a drain task renders. This describes
the implementation in this repository; change it with the code.

## Scope

In: levels (`trace`, `debug`, `info`, `warn`, `err`), scopes as enum literals, a compile-time floor per
scope, and run-time levels by scope and by sink; typed fields from an anonymous struct (integers, floats,
booleans, enums, errors, strings, optionals, aegis scalars, almanac's values, any type with `format`, and
structs, tagged unions, lists and stack traces of those); fields bound to a logger; spans that join a trace
over W3C Trace Context; a `std.log` backend; sinks for text (logfmt's shape), JSON Lines, OTLP, a chronicle
journal and the system's own log (journald, syslog, the Windows event log), text and JSON Lines to files that rotate; delivery at the call or queued; a limit on
what one callsite writes, and the last low-level records kept for an error.

Out, by decision:

- Metrics: counters and histograms are an aggregation engine, not records.
- Querying logs: chronicle's indexes and probe.
- A level above `err`: a log call never ends the program, so `fatal` and `panic` would name what the caller
  does next.
- A pattern language for a line's layout: the text sink takes the columns it writes, in order, and any other
  shape is a sink of the program's own.
- Tail sampling, a trace kept for how it ended: that is a collector's, which sees the whole trace.
- macOS's unified log, whose format its compiler makes from the call's own text.
- syslog over TCP or TLS: a connection with its retries is a log shipper's, which reads a file or listens
  on the machine.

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

**What a call borrows.** Everything a call is given may go when it returns. `log.with(fields)` makes a logger
whose every record has those fields first; it is a value holding them as they were given, so a text or a
pointer among them is borrowed until the last use of that logger, and read at each record. Nothing of them
is encoded until a call passes its level, and a call that has none takes the same path as before: the bound
fields and the call's are two parts of one encoding, joined at compile time. A span begun from such a logger
encodes them once into its own buffer, borrows nothing after that, and gives them to its records and its
children.

**A nested value is a field like any other.** A struct or a tagged union without `format` is an object, a
tuple, an array or a slice a list. One is encoded as a text is, a length and a cut mark before its bytes, so
the measuring, the cutting and the limit are the ones texts had; a member that does not fit is left out with
those after it, never cut in half. Depth is held to 16, which a type that points at itself could otherwise
pass without end. The text sink writes an object flat, `request.method=GET`.

**The callsite's place is asked for**, `log.at(@src())`: Zig gives a function no caller's location, and one
more argument to every call would be paid by those who do not want it. The place is part of the static `Site`,
so a record carries nothing for it.

**A stack trace is a field**, `blackbox.Stack.ofError(@errorReturnTrace())`: the return addresses, copied at the
call as numbers. Finding their names opens the program's debug information, far too slow for a call, so a
sink does it, where its options ask (`symbols`).

## Levels

A record is written where three levels let it: its scope's compile-time floor, the logger's level for its
scope, and a sink's. Run-time levels are one value, `Levels`: a level for every scope and other levels for
some, `off` among them. The logger has one and each sink has one, all changed by the same call while the
program logs, and the text `info,http=debug,db=off` reads into it. "Is it on" (`log.enabled(.debug)`) is the
question the call itself asks, and is answered by the same function.

What a call reads is one byte, the gate: the lowest level any scope and any sink lets through, doubled, with
its low bit set where the answer depends on more than the level. A call that is off is a load, a compare and
a branch, as it was with one level; a call that is on tests the low bit of the byte it has. Only where that
is set is the scope looked up: in a table of 64-bit cells, each a hash of a scope's name and its level, read
with plain loads. A change writes cells, then the level for every other scope, then the gate, under a lock that
only changes take, so each scope is at its old level or its new one and no call waits; a scope that has no level
of its own any more keeps its cell until the next change, at the new level for every scope. A sink's levels are looked at as the record is rendered,
a byte beside the lock taken for that sink; the gate already leaves out what no sink takes. A scope is told by
56 bits of a hash, so two scopes that share all of them, a chance of one in 2^56, would have one level.

**A limit on a callsite** (`Options.limit`) and **records kept for an error** (`Options.keep`) are answers to
the same question, behind the same bit. The limit writes a callsite's first few records in a period, then one
in so many or none, and the next period's first record says how many were left out; repeats are records of one
callsite, whatever their values, since comparing values would cost more than writing them. Levels above the
limit's are never held back, nor is a span. The kept records are those below their level: encoded into a ring
that overwrites its oldest, and written before the first record at `err` rendered after them, or when asked.

## The newest records, for a crash handler

`Options.tail` holds what was logged last, for `Logger.tail` to write from a panic's or a fault's handler. The
kept records are no answer to that: their ring stands under a lock, which the thread that crashed may hold, and a
task with an `Io` takes them out.

- **One ring for all threads**, in granules of 128 bytes: a stamp and 120 bytes of a record. A call reserves as many
  positions as its record takes with one atomic add, which is also the order the records are read in, claims each
  granule by its stamp, copies, and stamps them done. It waits for nobody: where a granule is still another call's, a
  lap behind, it reserves anew, some times over, and the record is counted (`Status.not_in_tail`) if that never helps.
- **A reader takes nothing and trusts nothing**: a record counts only where every stamp is its own before its bytes
  were read and after. So one half written, and one written over meanwhile, is left out, and the handler may stand in
  the middle of the call that was writing it.
- **Encoded once, before any lock.** A record the tail takes is encoded on the caller's stack, held, and sent on as
  those bytes, so one that then waits for a full queue, is dropped by it, or stands behind a sink that hangs is there
  already. One longer than a line of the tail, 1 KiB, is encoded for it apart, cut, and then as before: the cut is the
  tail's alone. The record a crash interrupts while it is being encoded is the one left out.
- **A level of its own**, whatever the logger's and the sinks' are. A call between the two is encoded for the tail
  alone; one below both costs the comparison it always did. What a callsite's limit leaves out is not there.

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
file nobody would close. `flush` is where a program reads a write's error, and `closeFailure` that of what
`deinit` wrote; a cancel waits while `deinit` writes, so it takes no record with it. Each hand-off takes the
file's advisory lock, looks up its end and writes there, since `std.Io` opens no file in append mode: three
calls more a flush, and no sink of the file, another process's included, writes over another's. Where no
lock can be had, on a system or a mount without them, the record is written at the end all the same.
The first hand-off to a file that was not empty when it was opened reads its last byte, under the same lock,
and writes a line break before the record where that line is unfinished: a program that ended part way
through a write costs its own record, never the next one's. Such a file is opened to be read as well; one
that may only be written gets the line break whatever its last line, which can leave an empty line and
never joins two.

**A file that rotates** (`LogFile.Rotation`) belongs to the sink, since only the sink knows where a line ends.
The file at the path is always the one written; at the size or the period the caller gave it is renamed to its
name and a number of ten digits, one more than the highest there, and a new one made. The numbers sort as the
files were written, whatever the clock did. All of it happens at a hand-off, under the file's lock and before
the hand-off is written, and only where the last one ended a line, so a line is in one file whole. The steps
are ordered so that dying between any two loses nothing: after the rename the records are in the numbered
file and the next open makes the new one. A rename never replaces. Where the rename or the new file fails, the
sink goes on in the file it has and tries again later. Several programs may share the path: each hand-off sees
whether the path still names its file, and follows. A file is deleted only when its name is the path's and ten
digits, its number is `keep` or more below the newest, and it is a regular file. blackbox does this on
`std.Io` alone: what it needs is a rename that refuses to replace, which std has, and a log synced to disk at
every record is chronicle's, so a package for durable files would add a dependency and no guarantee.

**The system's own logs** (`JournaldSink`, `SyslogSink`, `EventLogSink`) are the one place where blackbox calls the
system itself (`src/sys`): a Unix datagram and an event of the Windows log have no slot in `std.Io`. What each
makes of a record:

- journald gets fields, not a line, so a query by status or trace reads what the call gave. Every value goes in
  the protocol's form with a length, never in its shorter one that ends at a line break, so no value can begin a
  field. An entry too long for a datagram goes as a sealed file in memory, as systemd's library sends it.
- syslog gets the text sink's line after the head its receiver expects: a daemon on the machine the form its C
  library writes, which those daemons all read, and one over UDP RFC 5424's. A message is cut to the caller's
  buffer, since a receiver cuts what is past its own limit and does not say so.
- An event of the Windows log gets the line as its one string. No message file is installed: .NET's, which Windows
  has, prints that string alone, and one command registers it.

A send never blocks its thread. Where the receiver's queue is full the call sleeps through its `Io` and tries again, for
a time the caller sets, and then the record is lost and counted as any sink's failure is.

**Text a stranger wrote** reaches a line only escaped. In the text sink that is every control character of
ASCII and Latin-1 (a terminal takes U+009B as `ESC [`), the line and paragraph separators, the marks that
reorder a line for its reader, and every byte that is not UTF-8. JSON strings are escaped as JSON says, and
carry DEL and the Latin-1 controls as `\u00..` as well, since a JSON log is read in a terminal too.

## Traces between services

`TraceContext.parse` reads `traceparent` and `tracestate` as W3C Trace Context says and gives null for a
header that breaks it, so `log.spanUnder(io, .info, "request", context, fields)` joins the caller's trace or
starts a new one with no branch in the program. A later version is read by the parts version 00 has; a bad
`tracestate` is dropped and the trace kept. `span.context()` is what to send on. A trace its caller did not
sample is logged like any other and its spans are not exported, unless the exporter is told to.

A span's record ends with its duration, parent, kind and status as numbers, beside the `duration` and `parent`
fields a line shows. The text and JSON Lines sinks do not write kind and status: an error is the field `fail`
adds.

**OTLP** (`blackbox_otlp`) writes OTLP's JSON form, which every OTLP/HTTP receiver takes, so no Protobuf, and
gives each body to a function of the program's, which has the HTTP client, the address and the credentials.
Logs and spans go in batches of their own. Memory is three buffers of the caller's size, taken at `init`: one
filling for each signal and one being sent. Writing a record only fills a buffer, so a slow receiver holds up
no call. A batch the receiver could not take (408, 429, 502, 503, 504, or no answer) is sent again, later each time,
until `give_up`; meanwhile the buffers fill, and once one is full the newest records are dropped, each counted
as the sink's failure. A batch refused for any other reason is dropped at once and counted, since it would be
refused again. `stop` sends what is left once, within `Options.stop_within`, and drops the rest counted. A
span's `tracestate` is not exported, since its record does not hold it.

## Modules

`blackbox` depends on aegis and almanac alone, so the toolchain may log through it. `blackbox_jsonl`
(the JSON Lines sink, over strand), `blackbox_otlp` (the OTLP sink, over `blackbox_jsonl`) and
`blackbox_chronicle` (the chronicle sink, over chronicle and `blackbox_jsonl`) are each made by a function of
blackbox's `build.zig` (`jsonl`, `otlp`, `chronicle`), on the first ask and kept with the instance. strand and
chronicle are lazy dependencies those functions alone ask for, so a program on `blackbox` alone fetches neither. The build takes no options: every project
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
Levels changed while a task logs leave every scope at its old level or its new one. A log that rotates keeps every
line whole and in one file, and goes on after a death between any two of its steps. A `traceparent` of any bytes is
a context that is written back the same, or none. OTLP bodies are compared with ones worked out from its
specification, and the sink is run against a receiver that is busy, refuses, blocks or never answers, each record
sent or counted. Text of any bytes comes out as UTF-8 with nothing in it that acts on a line or a terminal.
