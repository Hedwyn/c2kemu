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
    const mod_tests = b.addTest(.{ .root_module = test_mod });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
}
