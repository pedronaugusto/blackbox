# Changelog

All notable changes to blackbox are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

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
