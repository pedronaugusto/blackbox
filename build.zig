const std = @import("std");

/// What a project that depends on blackbox builds: the `blackbox` module, which imports aegis and
/// almanac alone. Its sinks over other packages are `jsonl`'s, `otlp`'s and `chronicle`'s to make, on
/// first ask: strand and chronicle are lazy dependencies those functions ask for, so a program on
/// `blackbox` alone never fetches them. The build takes no options. The tests, checks and gate are
/// `dev`'s.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    _ = b.addModule("blackbox", .{
        .root_source_file = b.path("src/blackbox.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "aegis", .module = b.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis") },
            .{ .name = "almanac", .module = b.dependency("almanac", .{ .target = target, .optimize = optimize }).module("almanac") },
        },
    });
}

/// `blackbox_jsonl`, the JSON Lines sink, of the blackbox instance `dep`: over strand, on that
/// instance's `blackbox`, for its target and in its mode. Made on the first ask and kept with the
/// instance, so whatever asks one instance gets one module. Null until strand is fetched: return
/// from `build`, and Zig fetches it and runs the build again.
///
///     const blackbox = b.dependency("blackbox", .{ .target = target, .optimize = optimize });
///     const jsonl = @import("blackbox").jsonl(blackbox) orelse return;
///     program.root_module.addImport("blackbox_jsonl", jsonl);
pub fn jsonl(dep: *std.Build.Dependency) ?*std.Build.Module {
    const d = dep.builder;
    if (d.modules.get("blackbox_jsonl")) |made| return made;
    const core = dep.module("blackbox");
    const target = core.resolved_target.?;
    const optimize = core.optimize.?;
    const strand = d.dependencyLazy("strand", .{ .target = target, .optimize = optimize }) catch return null;
    return d.addModule("blackbox_jsonl", .{
        .root_source_file = d.path("src/jsonl.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "aegis", .module = d.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis") },
            .{ .name = "almanac", .module = d.dependency("almanac", .{ .target = target, .optimize = optimize }).module("almanac") },
            .{ .name = "blackbox", .module = core },
            .{ .name = "strand", .module = strand.module("strand") },
        },
    });
}

/// `blackbox_otlp`, the sink that sends records and spans to an OpenTelemetry receiver, over this instance's
/// `blackbox_jsonl`, whose strings it writes: made and kept as `jsonl` is, and null until strand is fetched.
pub fn otlp(dep: *std.Build.Dependency) ?*std.Build.Module {
    const d = dep.builder;
    if (d.modules.get("blackbox_otlp")) |made| return made;
    const core = dep.module("blackbox");
    const target = core.resolved_target.?;
    const optimize = core.optimize.?;
    const lines = jsonl(dep) orelse return null;
    return d.addModule("blackbox_otlp", .{
        .root_source_file = d.path("src/otlp.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "aegis", .module = d.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis") },
            .{ .name = "blackbox", .module = core },
            .{ .name = "blackbox_jsonl", .module = lines },
        },
    });
}

/// `blackbox_chronicle`, the chronicle sink, over chronicle and this instance's `blackbox_jsonl`,
/// which renders its records: made and kept as `jsonl` is, and null until chronicle and strand are
/// fetched.
pub fn chronicle(dep: *std.Build.Dependency) ?*std.Build.Module {
    const d = dep.builder;
    if (d.modules.get("blackbox_chronicle")) |made| return made;
    const core = dep.module("blackbox");
    const target = core.resolved_target.?;
    const optimize = core.optimize.?;
    // `jsonl` asks for strand before chronicle is asked for, and what it made is looked at after:
    // one pass marks both.
    const asked = jsonl(dep);
    const journal = d.dependencyLazy("chronicle", .{ .target = target, .optimize = optimize }) catch return null;
    const lines = asked orelse return null;
    return d.addModule("blackbox_chronicle", .{
        .root_source_file = d.path("src/chronicle.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "aegis", .module = d.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis") },
            .{ .name = "almanac", .module = d.dependency("almanac", .{ .target = target, .optimize = optimize }).module("almanac") },
            .{ .name = "blackbox", .module = core },
            .{ .name = "blackbox_jsonl", .module = lines },
            .{ .name = "chronicle", .module = journal.module("chronicle") },
        },
    });
}

/// blackbox's development: its tests and checks under preflight's gate. Run through bay.
pub fn dev(b: *std.Build, tools: type) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filter = b.option([]const u8, "test-filter", "Select tests by name");
    const package = b.dependency("blackbox", .{ .target = target, .optimize = optimize });
    const p = package.builder;
    const filters = if (test_filter) |filter| &.{filter} else &.{};
    const shakedown = b.dependency("shakedown", .{ .target = target, .optimize = optimize });
    const aegis = p.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis");
    const almanac = p.dependency("almanac", .{ .target = target, .optimize = optimize }).module("almanac");
    const blackbox = package.module("blackbox");
    const tests = b.addTest(.{
        .name = "blackbox-tests",
        .filters = filters,
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "aegis", .module = aegis },
                .{ .name = "almanac", .module = almanac },
                .{ .name = "shakedown", .module = shakedown.module("shakedown") },
            },
        }),
    });
    const check = b.step("check", "Compile the tests without running them");
    const test_step = b.step("test", "Run the tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    check.dependOn(&tests.step);
    // The sinks' tests and examples, over the modules a project gets, asked for as it asks. strand
    // and chronicle are lazy: one not fetched yet ends this configure pass, both asked for before
    // either is used, so one more pass is enough.
    const chronicle_asked = chronicle(package);
    const jsonl_sink = jsonl(package) orelse return;
    const otlp_sink = otlp(package) orelse return;
    const chronicle_sink = chronicle_asked orelse return;
    const strand = p.dependency("strand", .{ .target = target, .optimize = optimize });
    const journal = p.dependency("chronicle", .{ .target = target, .optimize = optimize });
    const module_tests = [_]struct { name: []const u8, root: []const u8, imports: []const std.Build.Module.Import }{
        .{ .name = "blackbox-jsonl-tests", .root = "src/testing/jsonl_test.zig", .imports = &.{
            .{ .name = "blackbox", .module = blackbox },
            .{ .name = "blackbox_jsonl", .module = jsonl_sink },
            .{ .name = "strand", .module = strand.module("strand") },
            .{ .name = "almanac", .module = almanac },
            .{ .name = "shakedown", .module = shakedown.module("shakedown") },
        } },
        .{ .name = "blackbox-otlp-tests", .root = "src/testing/otlp_test.zig", .imports = &.{
            .{ .name = "blackbox", .module = blackbox },
            .{ .name = "blackbox_otlp", .module = otlp_sink },
            .{ .name = "strand", .module = strand.module("strand") },
            .{ .name = "aegis", .module = aegis },
            .{ .name = "shakedown", .module = shakedown.module("shakedown") },
        } },
        .{ .name = "blackbox-chronicle-tests", .root = "src/testing/chronicle_test.zig", .imports = &.{
            .{ .name = "blackbox", .module = blackbox },
            .{ .name = "blackbox_chronicle", .module = chronicle_sink },
            .{ .name = "blackbox_jsonl", .module = jsonl_sink },
            .{ .name = "chronicle", .module = journal.module("chronicle") },
            .{ .name = "strand", .module = strand.module("strand") },
            .{ .name = "shakedown", .module = shakedown.module("shakedown") },
        } },
    };
    for (module_tests) |t| {
        const compiled = b.addTest(.{
            .name = t.name,
            .filters = filters,
            .root_module = b.createModule(.{ .root_source_file = p.path(t.root), .target = target, .optimize = optimize, .imports = t.imports }),
        });
        test_step.dependOn(&b.addRunArtifact(compiled).step);
        check.dependOn(&compiled.step);
    }
    // The README's JSON Lines example, run as part of the tests, where it writes its file.
    const jsonl_example = b.addExecutable(.{
        .name = "jsonl",
        .root_module = b.createModule(.{ .root_source_file = p.path("examples/jsonl.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "blackbox", .module = blackbox }, .{ .name = "blackbox_jsonl", .module = jsonl_sink } } }),
    });
    const run_jsonl_example = b.addRunArtifact(jsonl_example);
    run_jsonl_example.setCwd(p.path("."));
    test_step.dependOn(&run_jsonl_example.step);
    check.dependOn(&jsonl_example.step);
    // The README's OTLP example, run as part of the tests, over a receiver that takes everything.
    const otlp_example = b.addExecutable(.{
        .name = "otlp",
        .root_module = b.createModule(.{ .root_source_file = p.path("examples/otlp.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "blackbox", .module = blackbox }, .{ .name = "blackbox_otlp", .module = otlp_sink } } }),
    });
    test_step.dependOn(&b.addRunArtifact(otlp_example).step);
    check.dependOn(&otlp_example.step);
    // The README's chronicle example, run as part of the tests, where it keeps its journal.
    const chronicle_example = b.addExecutable(.{
        .name = "chronicle",
        .root_module = b.createModule(.{ .root_source_file = p.path("examples/chronicle.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "blackbox", .module = blackbox }, .{ .name = "blackbox_chronicle", .module = chronicle_sink } } }),
    });
    const run_chronicle_example = b.addRunArtifact(chronicle_example);
    run_chronicle_example.setCwd(p.path("."));
    test_step.dependOn(&run_chronicle_example.step);
    check.dependOn(&chronicle_example.step);
    // The floors a program sets in its own `std_options`, which a test's root cannot.
    const floors = b.addExecutable(.{
        .name = "floors",
        .root_module = b.createModule(.{ .root_source_file = p.path("src/testing/floors.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "blackbox", .module = blackbox }} }),
    });
    test_step.dependOn(&b.addRunArtifact(floors).step);
    check.dependOn(&floors.step);
    // The handlers a program sets at its root, and the crashes it does not come back from.
    const tail_crash = b.addExecutable(.{
        .name = "tail-crash",
        .root_module = b.createModule(.{ .root_source_file = p.path("src/testing/tail_crash.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "blackbox", .module = blackbox }} }),
    });
    test_step.dependOn(&b.addRunArtifact(tail_crash).step);
    check.dependOn(&tail_crash.step);
    // A secret logged by accident does not compile, nor does a field of a type no record holds.
    if (test_filter == null or std.mem.find(u8, "secret", test_filter.?) != null) {
        for (rejections, 0..) |message, case| {
            const rejection_options = b.addOptions();
            rejection_options.addOption(usize, "case", case);
            const rejected = b.addObject(.{
                .name = b.fmt("secret-rejected-{d}", .{case}),
                .root_module = b.createModule(.{
                    .root_source_file = p.path("src/testing/secret_rejected.zig"),
                    .target = target,
                    .optimize = optimize,
                    .imports = &.{
                        .{ .name = "aegis", .module = aegis },
                        .{ .name = "blackbox", .module = blackbox },
                    },
                }),
            });
            rejected.root_module.addOptions("rejection_options", rejection_options);
            rejected.expect_errors = .{ .contains = message };
            test_step.dependOn(&rejected.step);
            check.dependOn(&rejected.step);
        }
    }
    b.getInstallStep().dependOn(&tests.step);
    // The README's examples, run as part of the tests.
    const example = b.addExecutable(.{
        .name = "usage",
        .root_module = b.createModule(.{ .root_source_file = p.path("examples/usage.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "blackbox", .module = blackbox }} }),
    });
    const examples = b.step("examples", "Build and run the usage example");
    examples.dependOn(&b.addRunArtifact(example).step);
    test_step.dependOn(examples);
    check.dependOn(&example.step);
    // A project that depends on blackbox by path, with nothing to fetch from: it takes `blackbox`,
    // and each sink from the function that makes it. A second project takes `blackbox` alone, built
    // with neither strand nor chronicle there, so a `build` that asked for one would fail it.
    tools.preflight.addConsumerCheck(b, p, .{
        .package = "blackbox",
        .program = p.path("ci/consumer.zig"),
        .modules = &.{"blackbox"},
        .functions = &.{ "jsonl", "otlp", "chronicle" },
    });
    tools.preflight.addCi(b, p, .{
        .tests = test_step,
        .hardened = .{ .fuzz_step = "test", .tsan_step = "test" },
    });
}

/// What each case of src/testing/secret_rejected.zig is refused with.
const rejections = [_][]const u8{
    "the field fields.key holds one",
    "the field fields.bytes holds one",
    "the field fields.config.key holds one",
    "the field fields.message.args.0 holds one",
    "the field fields.message.args.0 holds one",
    "the field fields.message.args.0.server.tls.config.key holds one",
    "the field fields.key holds one",
    "the field fields.keys holds one",
    "or a struct, a tagged union, a list or an optional of those",
};
