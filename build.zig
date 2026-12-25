// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

const std = @import("std");

/// The programs in examples/, each with a text that its output has to contain.
const examples = [_]struct { name: []const u8, output: []const u8 }{
    .{ .name = "basic_parsing", .output = "\"postgres://localhost/mydb\"" },
    .{ .name = "document_graph", .output = "Alias: *shared" },
    .{ .name = "emitter", .output = "Round-trip successful: parsed 1 document(s)" },
    .{ .name = "error_handling", .output = "Error: max_depth_exceeded" },
    .{ .name = "schema_resolution", .output = "0755 (octal)   | str            | int(493)" },
    .{ .name = "streaming_parser", .output = "  - document1\n  - document2\n" },
    .{ .name = "validation", .output = "Errors (4):" },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const enable_tp = b.option(bool, "thread-pool", "Enable thread-pool-based parallelism") orelse true;

    // Single-source the library version from build.zig.zon so the package
    // manifest and the public `yaml.version` constant can never drift.
    const build_info = b.addOptions();
    build_info.addOption([]const u8, "version", @import("build.zig.zon").version);
    build_info.addOption(bool, "thread_pool", enable_tp);
    const build_info_mod = build_info.createModule();

    // Get thread_pool dependency if enabled. It is lazy: while it is not fetched,
    // this is null, and Zig fetches it and runs this function again.
    const tp_mod: ?*std.Build.Module = if (enable_tp) blk: {
        const tp_dep = b.lazyDependency("thread_pool", .{
            .target = target,
            .optimize = optimize,
        }) orelse break :blk null;
        break :blk tp_dep.module("thread_pool");
    } else null;

    // Parallel module
    const parallel_mod: ?*std.Build.Module = if (enable_tp) blk: {
        break :blk b.addModule("parallel", .{
            .root_source_file = b.path("src/parallel.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{},
        });
    } else null;
    if (parallel_mod) |pm| {
        if (tp_mod) |tm| pm.addImport("thread_pool", tm);
    }

    // Library module (for use as dependency)
    const yaml_mod = b.addModule("yaml", .{
        .root_source_file = b.path("src/yaml.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{},
    });
    if (tp_mod) |tm| yaml_mod.addImport("thread_pool", tm);
    yaml_mod.addImport("build_info", build_info_mod);

    // Unit tests (tests in src/yaml.zig)
    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/yaml.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    if (tp_mod) |tm| unit_tests.root_module.addImport("thread_pool", tm);
    unit_tests.root_module.addImport("build_info", build_info_mod);

    const run_unit_tests = b.addRunArtifact(unit_tests);

    // Acceptance tests (tests/accept.zig)
    const accept_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/accept.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    accept_tests.root_module.addImport("yaml", yaml_mod);

    const run_accept_tests = b.addRunArtifact(accept_tests);

    // Scanner tests (tests/scanner_test.zig)
    const scanner_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/scanner_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    scanner_tests.root_module.addImport("yaml", yaml_mod);

    const run_scanner_tests = b.addRunArtifact(scanner_tests);

    // Emitter tests (tests/emitter_test.zig)
    const emitter_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/emitter_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    emitter_tests.root_module.addImport("yaml", yaml_mod);

    const run_emitter_tests = b.addRunArtifact(emitter_tests);

    // Round-trip tests (tests/roundtrip_test.zig)
    const roundtrip_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/roundtrip_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    roundtrip_tests.root_module.addImport("yaml", yaml_mod);

    const run_roundtrip_tests = b.addRunArtifact(roundtrip_tests);

    // Quoted scalar tests (tests/quoted_scalar_test.zig)
    const quoted_scalar_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/quoted_scalar_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    quoted_scalar_tests.root_module.addImport("yaml", yaml_mod);

    const run_quoted_scalar_tests = b.addRunArtifact(quoted_scalar_tests);

    // Block structure tests (tests/block_structure_test.zig)
    const block_structure_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/block_structure_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    block_structure_tests.root_module.addImport("yaml", yaml_mod);

    const run_block_structure_tests = b.addRunArtifact(block_structure_tests);

    // Writer tests (tests/writer_test.zig)
    const writer_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/writer_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    writer_tests.root_module.addImport("yaml", yaml_mod);

    const run_writer_tests = b.addRunArtifact(writer_tests);

    // Typed scalar tests (tests/typed_scalar_test.zig)
    const typed_scalar_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/typed_scalar_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    typed_scalar_tests.root_module.addImport("yaml", yaml_mod);

    const run_typed_scalar_tests = b.addRunArtifact(typed_scalar_tests);

    // Compile-time parser tests (tests/comptime_test.zig)
    const comptime_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/comptime_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    comptime_tests.root_module.addImport("yaml", yaml_mod);

    const run_comptime_tests = b.addRunArtifact(comptime_tests);

    // Work bound tests (tests/work_bound_test.zig)
    const work_bound_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/work_bound_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    work_bound_tests.root_module.addImport("yaml", yaml_mod);

    const run_work_bound_tests = b.addRunArtifact(work_bound_tests);

    // File and reader tests (tests/input_test.zig)
    const input_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/input_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    input_tests.root_module.addImport("yaml", yaml_mod);

    const run_input_tests = b.addRunArtifact(input_tests);

    // Public API tests (tests/public_api_test.zig): every public declaration
    // compiles.
    const public_api_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/public_api_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    public_api_tests.root_module.addImport("yaml", yaml_mod);
    public_api_tests.root_module.addImport("options", build_info_mod);

    const run_public_api_tests = b.addRunArtifact(public_api_tests);

    // Parallel tests (tests/parallel_test.zig). Without the thread pool, they
    // have to be refused with this error.
    const parallel_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/parallel_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    parallel_tests.root_module.addImport("yaml", yaml_mod);
    if (!enable_tp) {
        parallel_tests.expect_errors = .{ .contains = "yaml.parallel needs the thread pool; build yaml without -Dthread-pool=false" };
    }

    const run_parallel_tests = if (enable_tp) &b.addRunArtifact(parallel_tests).step else &parallel_tests.step;

    // Test step runs all tests
    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_accept_tests.step);
    test_step.dependOn(&run_scanner_tests.step);
    test_step.dependOn(&run_emitter_tests.step);
    test_step.dependOn(&run_roundtrip_tests.step);
    test_step.dependOn(&run_quoted_scalar_tests.step);
    test_step.dependOn(&run_work_bound_tests.step);
    test_step.dependOn(&run_block_structure_tests.step);
    test_step.dependOn(&run_typed_scalar_tests.step);
    test_step.dependOn(&run_writer_tests.step);
    test_step.dependOn(&run_comptime_tests.step);
    test_step.dependOn(&run_input_tests.step);
    test_step.dependOn(&run_public_api_tests.step);
    test_step.dependOn(run_parallel_tests);

    // Separate step for just unit tests
    const unit_test_step = b.step("test-unit", "Run unit tests");
    unit_test_step.dependOn(&run_unit_tests.step);

    // Separate step for just acceptance tests
    const accept_test_step = b.step("test-accept", "Run acceptance tests");
    accept_test_step.dependOn(&run_accept_tests.step);

    // Separate step for scanner tests
    const scanner_test_step = b.step("test-scanner", "Run scanner tests");
    scanner_test_step.dependOn(&run_scanner_tests.step);

    // Separate step for emitter tests
    const emitter_test_step = b.step("test-emitter", "Run emitter tests");
    emitter_test_step.dependOn(&run_emitter_tests.step);

    // Separate step for round-trip tests
    const roundtrip_test_step = b.step("test-roundtrip", "Run round-trip tests");
    roundtrip_test_step.dependOn(&run_roundtrip_tests.step);

    // Separate step for quoted scalar tests
    const quoted_scalar_test_step = b.step("test-quoted-scalar", "Run quoted scalar resolution tests");
    quoted_scalar_test_step.dependOn(&run_quoted_scalar_tests.step);

    // Separate step for work bound tests
    const work_bound_test_step = b.step("test-work-bound", "Run bounded-work tests");
    work_bound_test_step.dependOn(&run_work_bound_tests.step);

    // Separate step for file and reader tests
    const input_test_step = b.step("test-input", "Run file and reader tests");
    input_test_step.dependOn(&run_input_tests.step);

    // Separate step for public API tests
    const public_api_test_step = b.step("test-public-api", "Compile and check every public declaration");
    public_api_test_step.dependOn(&run_public_api_tests.step);

    // Separate step for parallel tests
    const parallel_test_step = b.step("test-parallel", "Run parallel operation tests");
    parallel_test_step.dependOn(run_parallel_tests);

    // YAML Test Suite runner executable
    const suite_runner = b.addExecutable(.{
        .name = "yaml-test-suite",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/yaml_test_suite.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    suite_runner.root_module.addImport("yaml", yaml_mod);

    const run_suite = b.addRunArtifact(suite_runner);
    const suite_step = b.step("test-suite", "Run YAML test suite");
    suite_step.dependOn(&run_suite.step);

    // YAML Test Suite tests (for zig build test)
    const suite_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/yaml_test_suite.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    suite_tests.root_module.addImport("yaml", yaml_mod);
    const run_suite_tests = b.addRunArtifact(suite_tests);

    // Add suite tests to main test step
    test_step.dependOn(&run_suite_tests.step);

    // Check step (compile without running)
    const check_mod = b.createModule(.{
        .root_source_file = b.path("src/yaml.zig"),
        .target = target,
        .optimize = optimize,
    });
    if (tp_mod) |tm| check_mod.addImport("thread_pool", tm);
    check_mod.addImport("build_info", build_info_mod);
    const check = b.addTest(.{
        .root_module = check_mod,
    });
    const check_step = b.step("check", "Check for compilation errors");
    check_step.dependOn(&check.step);

    // Examples: `check` compiles them, `examples` and `test` also run them.
    const examples_step = b.step("examples", "Build and run the examples");
    for (examples) |example| {
        const example_exe = b.addExecutable(.{
            .name = example.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("examples/{s}.zig", .{example.name})),
                .target = target,
                .optimize = optimize,
            }),
        });
        example_exe.root_module.addImport("yaml", yaml_mod);
        check_step.dependOn(&example_exe.step);

        const run_example = b.addRunArtifact(example_exe);
        run_example.expectExitCode(0);
        run_example.addCheck(.{ .expect_stderr_match = example.output });
        examples_step.dependOn(&run_example.step);
    }
    test_step.dependOn(examples_step);

    // Debug runner executable
    const debug_runner = b.addExecutable(.{
        .name = "debug-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/debug_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    debug_runner.root_module.addImport("yaml", yaml_mod);

    const run_debug = b.addRunArtifact(debug_runner);
    const debug_step = b.step("debug-test", "Run debug tests");
    debug_step.dependOn(&run_debug.step);

    // Benchmarks executable
    const bench_runner = b.addExecutable(.{
        .name = "yaml-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/benchmarks.zig"),
            .target = target,
            .optimize = .ReleaseFast,
        }),
    });
    bench_runner.root_module.addImport("yaml", yaml_mod);

    const run_bench = b.addRunArtifact(bench_runner);
    const bench_step = b.step("bench", "Run performance benchmarks");
    bench_step.dependOn(&run_bench.step);

    // Fuzz tests
    const fuzz_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/fuzz_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    fuzz_tests.root_module.addImport("yaml", yaml_mod);

    const run_fuzz_tests = b.addRunArtifact(fuzz_tests);
    const fuzz_test_step = b.step("test-fuzz", "Run fuzz tests (use --fuzz for continuous fuzzing)");
    fuzz_test_step.dependOn(&run_fuzz_tests.step);

    // Parallel benchmark
    const parallel_bench_step = b.step("bench-parallel", "Run parallel operations benchmark (use with -Doptimize=ReleaseFast)");
    if (parallel_mod) |pm| {
        const parallel_bench_exe = b.addExecutable(.{
            .name = "parallel_bench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("bench/parallel_bench.zig"),
                .target = target,
                .optimize = .ReleaseFast,
            }),
        });
        parallel_bench_exe.root_module.addImport("parallel", pm);
        check_step.dependOn(&parallel_bench_exe.step);

        const run_parallel_bench = b.addRunArtifact(parallel_bench_exe);
        parallel_bench_step.dependOn(&run_parallel_bench.step);
    } else {
        parallel_bench_step.dependOn(&b.addFail("bench-parallel needs the thread pool; run it without -Dthread-pool=false").step);
    }

    // API documentation from the doc comments
    const docs_lib = b.addLibrary(.{ .name = "yaml", .root_module = yaml_mod });
    const install_docs = b.addInstallDirectory(.{
        .source_dir = docs_lib.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    const docs_step = b.step("docs", "Generate the API documentation in zig-out/docs");
    docs_step.dependOn(&install_docs.step);
}
