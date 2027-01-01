# Changelog

All notable changes to blackbox are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

## [0.5.0] - 2027-01-01

### Breaking

- `blackbox.Logger.Options` has one more field with a default, `tail`, and `blackbox.Logger.Status` one more, `not_in_tail`.

### Added

- `blackbox.Logger.tail` writes the newest records, held in memory with `Options.tail`, from a panic's or a fault's handler: it allocates nothing, takes no lock and waits for no thread, so it may be called with any thread stopped in the middle of a log call.

### Changed

- Developed on preflight 0.28.1.

## [0.4.0] - 2027-01-01

### Breaking

- The JSON Lines sink is on strand 0.21 and the chronicle sink on chronicle 0.16: a program that uses either beside blackbox moves to it.

### Added

- `blackbox.JournaldSink`: each record as an entry of systemd's journal, its level, scope, time, place, ids and every field of it a field of the entry, over journald's own protocol and with no library.
- `blackbox.SyslogSink`: each record as a message to this machine's syslog daemon, in the form its C library sends, or to one over UDP in RFC 5424's.
- `blackbox.EventLogSink`: each record as an event of the Windows event log.

### Changed

- Pins strand 0.21.0 and chronicle 0.16.0; developed on preflight 0.28.1.

## [0.3.0] - 2026-12-30

### Breaking

- `blackbox.Logger.Options` has three more fields with defaults, `max_scope_levels`, `limit` and `keep`, and `blackbox.Logger.Status` one more, `limited`; `blackbox.Logger.drainer` is the future of a task that returns nothing, and `blackbox.Logger.core` holds a gate and filters in place of its `level`.
- `blackbox.Span.begin` takes a `Span.Start`, then the bound fields and the span's own, in place of eight arguments; `blackbox.Scoped(scope)` and `blackbox.Span` have fields more. A program that opens its spans through a scope's `span` changes nothing.
- `blackbox.Record` has two more fields, `sampled`, whether its trace is to be recorded, and `ended`, a span's end as numbers; `blackbox.Record.Head` has two of the same names, and `blackbox.Site` has `source`, all with defaults.
- `blackbox.TextSink` has `output`, a `blackbox.Output`, in place of `blackbox.TextSink.writer` and `blackbox.TextSink.lines`, and `blackbox_jsonl.JsonlSink` in place of its own union and `blackbox_jsonl.JsonlSink.lines` and `blackbox_jsonl.JsonlSink.asked`. `blackbox_jsonl.JsonlSink.Output`, `blackbox_jsonl.JsonlSink.Appended` and `blackbox_jsonl.JsonlSink.Opened` are gone: `blackbox.Output`, `blackbox.LogFile` and `blackbox.LogFile.Opened`. So `blackbox_jsonl.JsonlSink.output` is of the new type, and `blackbox_jsonl.JsonlSink.Opened.file`, `blackbox_jsonl.JsonlSink.Opened.writer` and `blackbox_jsonl.JsonlSink.Opened.joins` are `blackbox.LogFile.Opened`'s.
- What `blackbox.Record.fields` gives counts in a `usize`: its private field `Iterator.left` was a `u16`.
- `blackbox.Value` has three more members, `object`, `list` and `stack`: a sink that switches over a field's value writes them too.

### Added

- A field may be a struct, a tagged union, a tuple, an array or a slice of anything a field may be: an object or a list (`blackbox.Object`, `blackbox.List`), which the text sink writes as `request.method=GET` and `[1,2]`, and the JSON Lines sink as JSON's. What the record's limit leaves out of one is marked, as a cut text is, and one is held to 16 deep.
- `blackbox.TraceContext` reads and writes W3C Trace Context's `traceparent` and `tracestate`. `spanUnder` on a scope's calls begins a span under a caller's, and `Span.context` gives what to send on. A header that breaks the form begins a new trace.
- `blackbox_otlp`, made by `otlp` in `build.zig`: a sink that sends records and spans to an OpenTelemetry receiver as OTLP's JSON form, through a function of the program's that makes the request. Batches, their retries and the memory they take are bounded, and what is lost is counted.
- `blackbox_jsonl.writeString`, `blackbox_jsonl.writeText`, `blackbox_jsonl.writeStringThen` and `blackbox_jsonl.writeFloat`: the JSON Lines sink's own strings and numbers, for a sink over it.
- `limit` in the logger's options: each callsite's first few records in a period, then one in so many or none. The next period says how many were left out, and `Status.limited` counts them.
- `keep` in the logger's options: the last records below the levels written, in a buffer of a set size, written before the next error or by `Logger.writeKept`.
- `blackbox.Stack`: a stack trace as a field, an error's (`Stack.ofError(@errorReturnTrace())`) or one the program captured. A sink writes its addresses, or with `symbols` in its options the file, line and function at each; `blackbox.Frames` and `blackbox.symbols.text` are what a sink of a program's own reads them with.
- `Span.kind` and `Span.status`, and `Span.fail`, which sets the status and records the error; `Record.ended` has them with the span's duration and parent as numbers, for a sink that writes spans in a form of their own, and `Record.given` the fields without those two.
- `columns` in the text sink's options (`blackbox.Column`): what a line holds, in order, among them the time of day alone and journald's `<6>`.
- `names` in the JSON Lines sink's options (`blackbox_jsonl.Names`): the names of a record's own members, or none for one left out.
- `Record.Repeat` numbers a name a record gives twice, for a format whose reader refuses it.
- `rotation` in the options of `TextSink.open` and `JsonlSink.open`: the file is renamed to its name and a number at a size, each period or both, and the oldest past `keep` are deleted. No line is cut or lost at the change, the new file has the old one's permissions, and `rotationFailure` says why a change failed.
- `TextSink.open` appends to a file, with `flush`, `deinit`, `reopen` and `openFailure` as `JsonlSink` has them.
- `blackbox.Output` and `blackbox.LogFile`, where those sinks write, for a sink of a program's own.
- `closeFailure` on `TextSink`, `JsonlSink`, `blackbox.Output` and `blackbox.LogFile`: why what a sink held as `deinit` closed it was not written (`blackbox.LogFile.CloseError`).
- `Logger.setLevels` changes the levels written, by scope, while the program logs; `Logger.setSinkLevels` does so for one sink. No call takes a lock or writes an atomic for it, and one that is off costs what it did.
- `blackbox.Levels`: a level for every scope and others for some, `off` among them. `Levels.parse` reads one from text, `info,http=debug,db=off`, and names the part it refuses; `{f}` writes it back.
- `enabled` on a scope's calls and on a span: whether a record at a level would be written now.
- `with(fields)` on a scope's calls: the same calls with those fields first in every record and in every span begun from them. `Scoped(.http).With(Fields)` names the type.
- `at(@src())` on a scope's calls and on a span: the record carries the call's file, line and function (`Site.source`), written by the text sink as `source=src/main.zig:42` and by the JSON Lines sink as `slog` writes `source`.
- `Level.parse` reads a level's name, and `Level.name` gives it.

### Changed

- Pins aegis 0.7.0, almanac 0.3.0, strand 0.19.0 and chronicle 0.14.0.

### Fixed

- The text sink escapes the control characters of Latin-1 (a terminal takes U+009B as an escape sequence's start), line and paragraph separators, the marks that turn the direction of text, and bytes that are not UTF-8. It wrote them as they were.
- The JSON Lines sink and the chronicle sink write DEL and the control characters of Latin-1 as `\u00..`. JSON lets them stand, and a terminal the line was read in acted on them.
- `rotation` deletes the old files past `keep` once the new file is open. Where that cannot be made, the file renamed keeps the records written to it until then, with `keep = 0` too.
- A `JsonlSink` closed by a canceled task writes what it holds, and the cancel ends the task's next wait.

## [0.2.1] - 2026-12-27

### Changed

- Every name a module exports has a doc comment.
- Pins chronicle 0.13.1.

## [0.2.0] - 2026-12-25

### Breaking

- The modules `blackbox_jsonl` and `blackbox_chronicle` are made when a build asks for them: `@import("blackbox").jsonl(dependency) orelse return` in `build.zig`, in place of `dependency.module("blackbox_jsonl")`, and `@import("blackbox").chronicle(dependency) orelse return`, in place of `dependency.module("blackbox_chronicle")`. Each fetches what it needs on the first ask, and a program that uses `blackbox` alone fetches neither strand nor chronicle. The names a program imports are the same.
- `JsonlSink.close` is gone: `flush(io)` for the error, `deinit(io)` to close.
- `JsonlSink.Appended` has one field for `JsonlSink.Appended.opened` and `JsonlSink.Appended.failure`, which are gone: `JsonlSink.Appended.state`, which is `.open`, `.failed` with the error, or `.closed`.
- `JsonlSink.Opened` has one more field, `joins`, private to the sink.
- `Span.begin` takes its scope's compile-time floor after the scope's name, and `Span` holds it as `floor`. A program that opens its spans through a scope's `span` changes nothing.
- `Record.message` returns a `Text`, whose `cut` says that the record's limit cut a `std.log` message: a sink that wrote `record.message()` writes `record.message().bytes`, and a mark where `cut` is set.
- `ChronicleSink.appendFailure` returns chronicle 0.13's wider `AppendError`.
- A span's `parent` is written as every id is, 16 hex digits, the text its parent's own record has for `span`: a string in JSON Lines and in a chronicle journal, where it was a decimal number.

### Added

- `Logger.start` runs the drain on a task the logger owns, and does nothing under `.sync`. `Logger.stop` ends that task once it has rendered what is queued. `Logger.drain` stays, for a program that runs it on a task of its own and ends it.
- `JsonlSink.flush` hands what the sink holds to the file or the writer. `JsonlSink.deinit` writes what is left as best it can, then closes the file; a sink over a writer only flushes it.
- `blackbox.Lines` writes whole lines through a writer, for a sink that writes each record as one: the text and JSON Lines sinks write through it.

### Changed

- Pins aegis 0.6.0, almanac 0.2.0, strand 0.18.0 and chronicle 0.13.0.
- `Logger.deinit` stops the drain the logger started, then frees.
- `Producer.release` renders what is queued and returns with the ring freed. With a drain running it left both to the drain's next turn, which read and freed the ring after the allocator given to `Logger.producer` could be gone.
- A field named as a member its record has already (`level`, `msg`, or one a span was given twice) is written in JSON Lines and in a journal with a number after its name, `level_2`, where the line had two members of one name.

### Fixed

- A canceled `Logger.drain` ends within two turns however much other tasks go on logging: the turn it is in, then a last one of what the queues hold at that moment. It saw the cancel only when every queue was empty, so it could run for as long as they logged.
- A record written to a `JsonlSink` after its file was closed fails and is counted, where it opened the file again and left it open.
- A `[N]u8` field given by value, or an optional one, is written with the array's own bytes.
- A field or a `std.log` argument that holds a secret is refused at compile time however deep it holds it, and through an error union. The check looks at each type once, so an argument that reaches many types compiles.
- A record never takes more than `max_record` bytes: the fields that do not fit with every text cut are left out, and the record counts as cut. A span's fields past its buffer are held to the same.
- A queue or a producer's ring that has been rendered empty takes any record up to `max_record`: each holds at least twice that, and a smaller `capacity` is rounded up.
- A sink that takes records but fails to hand them on (a full disk, a journal that refuses appends) is reported to the other sinks once for each run of failures.
- The report of a sink whose flush failed is flushed too, in the sinks before it as in those after, so a `ChronicleSink` holds no record when its logger is freed.
- `std_log.uninstall` returns once no `std.log` call on any thread holds the logger, so `deinit` can follow it while libraries' threads go on logging. `install` waits so for the logger installed before it.
- A record logged through a span passes or fails its scope's own floor in `log_scope_levels`, as one logged through the scope does.
- A text or JSON Lines record whose write fails leaves no part of its line in the writer's buffer, and one longer than the buffer that breaks off on its way out is ended before the next, so every record that is not counted as failed is a line of its own.
- A `JsonlSink` on a file appends to it as it is at each hand-off, under the file's advisory lock where one can be had: sinks of several programs on one file keep each other's records, and a file truncated by another program goes on from its new end.
- A field or a `std.log` argument whose `format` returns an error is written up to there, marked as cut, where it stopped the program.
- A `std.log` message the record's limit cut ends in `…`, in every sink, as a field's text does.
- A `ChronicleSink` loses no record to another in its batch: one with a repeated name is appended, and one longer than the journal's `max_record_bytes` is lost alone, where either took every record of the drain's turn with it.
- A `JsonlSink` that opens, or opens again, a file whose last line is unfinished ends that line before its first record, so the record is a line of its own.

## [0.1.1] - 2026-12-21

### Changed

- Development on preflight 0.23.1, the workflow generated for it; `site` in ci/preflight.json says what the package is in a release's `site.json`.
- `build` adds the sink modules `blackbox_jsonl` and `blackbox_chronicle` with their options written in each call (roots `src/jsonl.zig` and `src/chronicle.zig`), where a function built them, so preflight's release check reads what a release exports from `build.zig`'s text. The modules are the same.
- Pins aegis 0.5.1, almanac 0.1.1, strand 0.16.1 and chronicle 0.11.1.

## [0.1.0] - 2026-12-19

### Added

- Structured records: levels, scopes with compile-time floors and a run-time level, typed fields
  from an anonymous struct, secrets refused at compile time.
- `blackbox_jsonl`, the JSON Lines sink, a module every build declares over strand, a lazy
  dependency compiled only where a program imports the sink: `JsonlSink` writes a record as one JSON object in `slog`'s shape to a writer,
  or appends to a file that `reopen` opens again by its path after a rotation (`openFailure` says
  why an open failed; the records meanwhile fail and are counted).
- `JsonlSink.Output`, `JsonlSink.Appended` and `JsonlSink.Opened` are public, the types of its `output`
  field, which a caller can reach. The file the sink opens is held by aegis's `own.File`, which
  closes it once, beside the writer at its end.
- `blackbox_chronicle`, the chronicle sink, declared the same way over chronicle and strand:
  `ChronicleSink` appends each record to a
  `chronicle.Journal(chronicle.Raw)` as the JSON Lines sink's object, the records of a turn of the
  drain in one `appendAll` (`Options.commit`, `.group` by default), a batch past
  `Options.batch_bytes` before the turn ends; `lostRecords` and `appendFailure` say what a failed
  append took. The build takes no options: a program chooses a sink by importing it.
- The logger flushes every sink after each turn of the drain, after each record rendered at the
  call, and after a producer renders its own ring, so a sink may batch what one of those renders.
- A turn of the drain stops, naming it, at a queued record that runs past what its writer
  published, where it read on a lap at a time and rendered with no end.

### Changed

- Requires Zig 0.17.1 (`minimum_zig_version`), the family's Zig.
