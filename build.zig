//! Build script: emulator library, CLI executable and tests.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("c2000_emulator", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
    });

    const easycli = b.dependency("zig_easy_cli", .{}).module("parser");

    const exe = b.addExecutable(.{
        .name = "c2000_emulator",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "c2000_emulator", .module = mod },
                .{ .name = "parser", .module = easycli },
            },
        }),
    });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run the app");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    // Tests get their own module so that example binaries used as fixtures are not
    // importable from the library module.
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_mod.addAnonymousImport("led_blink_elf", .{
        .root_source_file = b.path("examples/led_blink/led_blink.out"),
    });
    test_mod.addAnonymousImport("led_blink_dis", .{
        .root_source_file = b.path("examples/led_blink/led_blink.dis"),
    });
    test_mod.addAnonymousImport("flash_blink_elf", .{
        .root_source_file = b.path("examples/flash_blink/flash_blink.out"),
    });
    test_mod.addAnonymousImport("watchdog_reset_elf", .{
        .root_source_file = b.path("examples/watchdog_reset/watchdog_reset.out"),
    });
    test_mod.addAnonymousImport("timer_poll_elf", .{
        .root_source_file = b.path("examples/timer_poll/timer_poll.out"),
    });
    test_mod.addAnonymousImport("rts_math_elf", .{
        .root_source_file = b.path("examples/rts_math/rts_math.out"),
    });
    const mod_tests = b.addTest(.{ .root_module = test_mod });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    // Always rerun: `zig build test` reports results instead of "cached".
    run_mod_tests.has_side_effects = true;

    // ISA coverage audit over dis2000 listings: `zig build isa-audit -- <listing.dis>...`.
    const decode_mod = b.createModule(.{
        .root_source_file = b.path("src/decode.zig"),
        .target = target,
        .optimize = optimize,
    });
    const audit_mod = b.createModule(.{
        .root_source_file = b.path("tools/isa_audit.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "decode", .module = decode_mod }},
    });
    const audit_exe = b.addExecutable(.{ .name = "isa_audit", .root_module = audit_mod });
    const audit_step = b.step("isa-audit", "Report instructions of dis2000 listings the emulator does not support");
    const audit_cmd = b.addRunArtifact(audit_exe);
    audit_cmd.setCwd(b.path("."));
    audit_cmd.addPassthruArgs();
    audit_step.dependOn(&audit_cmd.step);

    // Throughput benchmark, always optimized: `zig build bench [-- [--cycles <n>] <image.out>...]`.
    const bench_lib = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    const bench_exe = b.addExecutable(.{
        .name = "bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/bench.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "c2000_emulator", .module = bench_lib }},
        }),
    });
    const bench_step = b.step("bench", "Report emulator throughput (MIPS) on the example images");
    const bench_cmd = b.addRunArtifact(bench_exe);
    bench_cmd.setCwd(b.path("."));
    bench_cmd.has_side_effects = true;
    bench_cmd.addPassthruArgs();
    bench_step.dependOn(&bench_cmd.step);

    const audit_tests = b.addTest(.{ .root_module = audit_mod });
    const run_audit_tests = b.addRunArtifact(audit_tests);
    run_audit_tests.has_side_effects = true;

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_audit_tests.step);
}
