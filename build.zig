//! Build script: emulator library, CLI executable with its plugins, and tests.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Plugin API, shared by the emulator and Zig plugins.
    const plugin_api = b.addModule("c2k_plugin", .{
        .root_source_file = b.path("include/c2k_plugin.zig"),
    });
    const plugin_api_import: std.Build.Module.Import = .{ .name = "c2k_plugin", .module = plugin_api };
    // Host CAN backend, selected by OS: SocketCAN on Linux, PCAN-Basic on Windows.
    // Imported as `host_can_backend` by the wrappers in src/vbus/can/.
    const canzig = b.dependency("canzig", .{ .target = target, .optimize = optimize });
    const host_can_backend_import: std.Build.Module.Import = .{
        .name = "host_can_backend",
        .module = canzig.module(if (target.result.os.tag == .linux) "socketcan" else "pcan"),
    };

    const mod = b.addModule("c2kemu", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .imports = &.{ plugin_api_import, host_can_backend_import },
    });

    const plugin_sources = b.option(
        []const std.Build.LazyPath,
        "plugin",
        "Plugin compiled into the emulator: .zig, .c or .cpp file, relative to the invocation directory (repeatable)",
    ) orelse &.{};
    const plugins = pluginRegistry(b, plugin_api, plugin_sources, target, optimize);

    const easycli = b.dependency("zig_easy_cli", .{}).module("parser");

    const exe = b.addExecutable(.{
        .name = "c2kemu",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "c2kemu", .module = mod },
                .{ .name = "parser", .module = easycli },
                .{ .name = "plugin_registry", .module = plugins },
            },
        }),
    });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run the app");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    // Native UI (separate executable, attaches to a run over the watch protocol).
    // raylib for window and input, ImGui and ImPlot through zgui, rlImGui as ImGui backend on raylib.
    {
        // Both display backends: Wayland natively, X11 as fallback (needs wayland-scanner and the Wayland headers).
        const raylib_dep = b.dependency("raylib_zig", .{
            .target = target,
            .optimize = optimize,
            .linux_display_backend = .Both,
        });
        const zgui_dep = b.dependency("zgui", .{ .target = target, .optimize = optimize, .with_implot = true });
        const raylib_artifact = raylib_dep.artifact("raylib");
        // rlImGui is compiled into zgui's imgui module: same ImGui headers and macros.
        const imgui_mod = zgui_dep.module("imgui");
        imgui_mod.linkLibrary(raylib_artifact);
        imgui_mod.addIncludePath(b.path("third_party/rlimgui"));
        imgui_mod.addCMacro("NO_FONT_AWESOME", "");
        // The pointer is followed even when the window reports no focus: tiling compositors flip the focus flag
        // while the pointer rests on the window, and every click made in a frame without focus was lost.
        imgui_mod.addCMacro("RLIMGUI_ALWAYS_TRACK_MOUSE", "");
        imgui_mod.addCSourceFile(.{
            .file = b.path("third_party/rlimgui/rlImGui.cpp"),
            .flags = &.{"-fno-sanitize=undefined"},
        });
        imgui_mod.addCSourceFile(.{
            .file = b.path("src/ui/implot_extra.cpp"),
            .flags = &.{"-fno-sanitize=undefined"},
        });
        const ui_exe = b.addExecutable(.{
            .name = "c2kemu-ui",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/ui/main.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "c2kemu", .module = mod },
                    .{ .name = "raylib", .module = raylib_dep.module("raylib") },
                    .{ .name = "zgui", .module = zgui_dep.module("root") },
                },
            }),
        });
        ui_exe.root_module.linkLibrary(zgui_dep.artifact("imgui"));
        b.installArtifact(ui_exe);
        const ui_step = b.step("ui", "Build the native UI");
        ui_step.dependOn(&b.addInstallArtifact(ui_exe, .{}).step);
    }

    // Tests get their own module so that example binaries used as fixtures are not
    // importable from the library module.
    const test_optimize = b.option(
        std.builtin.OptimizeMode,
        "test-optimize",
        "Optimization mode of the library tests (default: ReleaseFast, the emulator loop is slow in Debug)",
    ) orelse .fast;
    const test_timing = b.option(bool, "test-timing", "Report the slowest library tests") orelse false;
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = test_optimize,
        .imports = &.{ plugin_api_import, host_can_backend_import },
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
    test_mod.addAnonymousImport("flash_blink_hex", .{
        .root_source_file = b.path("examples/flash_blink/flash_blink.hex"),
    });
    test_mod.addAnonymousImport("watchdog_reset_elf", .{
        .root_source_file = b.path("examples/watchdog_reset/watchdog_reset.out"),
    });
    test_mod.addAnonymousImport("watchdog_isr_elf", .{
        .root_source_file = b.path("examples/watchdog_isr/watchdog_isr.out"),
    });
    test_mod.addAnonymousImport("nmi_watchdog_elf", .{
        .root_source_file = b.path("examples/nmi_watchdog/nmi_watchdog.out"),
    });
    test_mod.addAnonymousImport("timer_poll_elf", .{
        .root_source_file = b.path("examples/timer_poll/timer_poll.out"),
    });
    test_mod.addAnonymousImport("timer_isr_elf", .{
        .root_source_file = b.path("examples/timer_isr/timer_isr.out"),
    });
    test_mod.addAnonymousImport("adc_isr_elf", .{
        .root_source_file = b.path("examples/adc_isr/adc_isr.out"),
    });
    // F28004x build (`make -C examples/adc_isr DEVICE=f28004x`).
    test_mod.addAnonymousImport("adc_isr_f28004x_elf", .{
        .root_source_file = b.path("examples/adc_isr/f28004x/adc_isr.out"),
    });
    // F28004x build (`make -C examples/cmpss_trip DEVICE=f28004x`).
    test_mod.addAnonymousImport("cmpss_trip_f28004x_elf", .{
        .root_source_file = b.path("examples/cmpss_trip/f28004x/cmpss_trip.out"),
    });
    // F28004x build (`make -C examples/fsi_spi_loopback DEVICE=f28004x`).
    test_mod.addAnonymousImport("fsi_spi_loopback_f28004x_elf", .{
        .root_source_file = b.path("examples/fsi_spi_loopback/f28004x/fsi_spi_loopback.out"),
    });
    test_mod.addAnonymousImport("epwm_soc_elf", .{
        .root_source_file = b.path("examples/epwm_soc/epwm_soc.out"),
    });
    test_mod.addAnonymousImport("rts_math_elf", .{
        .root_source_file = b.path("examples/rts_math/rts_math.out"),
    });
    // F28004x build (`make -C examples/rts_math DEVICE=f28004x`): FPU32 code paths.
    test_mod.addAnonymousImport("rts_math_f28004x_elf", .{
        .root_source_file = b.path("examples/rts_math/f28004x/rts_math.out"),
    });
    test_mod.addAnonymousImport("int_math_elf", .{
        .root_source_file = b.path("examples/int_math/int_math.out"),
    });
    test_mod.addAnonymousImport("int_math_f28004x_elf", .{
        .root_source_file = b.path("examples/int_math/f28004x/int_math.out"),
    });
    // F28004x only (`make -C examples/iq_math DEVICE=f28004x`): IQmath, FPU32.
    test_mod.addAnonymousImport("iq_math_f28004x_elf", .{
        .root_source_file = b.path("examples/iq_math/f28004x/iq_math.out"),
    });
    test_mod.addAnonymousImport("float_math_elf", .{
        .root_source_file = b.path("examples/float_math/float_math.out"),
    });
    test_mod.addAnonymousImport("float_math_f28004x_elf", .{
        .root_source_file = b.path("examples/float_math/f28004x/float_math.out"),
    });
    test_mod.addAnonymousImport("flash_program_elf", .{
        .root_source_file = b.path("examples/flash_program/flash_program.out"),
    });
    // F28004x build (`make -C examples/flash_program DEVICE=f28004x`): F021 Flash API.
    test_mod.addAnonymousImport("flash_program_f28004x_elf", .{
        .root_source_file = b.path("examples/flash_program/f28004x/flash_program.out"),
    });
    test_mod.addAnonymousImport("i2c_eeprom_elf", .{
        .root_source_file = b.path("examples/i2c_eeprom/i2c_eeprom.out"),
    });
    test_mod.addAnonymousImport("mcan_echo_elf", .{
        .root_source_file = b.path("examples/mcan_echo/mcan_echo.out"),
    });
    test_mod.addAnonymousImport("mcan_echo_isr_elf", .{
        .root_source_file = b.path("examples/mcan_echo_isr/mcan_echo_isr.out"),
    });
    test_mod.addAnonymousImport("dcan_echo_elf", .{
        .root_source_file = b.path("examples/dcan_echo/dcan_echo.out"),
    });
    test_mod.addAnonymousImport("dcan_echo_isr_elf", .{
        .root_source_file = b.path("examples/dcan_echo_isr/dcan_echo_isr.out"),
    });
    test_mod.addAnonymousImport("dcan_echo_isr_f28004x_elf", .{
        .root_source_file = b.path("examples/dcan_echo_isr/f28004x/dcan_echo_isr.out"),
    });
    // F28004x build (`make -C examples/dcan_echo DEVICE=f28004x`): CANA of the F28004x.
    test_mod.addAnonymousImport("dcan_echo_f28004x_elf", .{
        .root_source_file = b.path("examples/dcan_echo/f28004x/dcan_echo.out"),
    });
    // COFF ABI builds (`make -C examples/<example> DEVICE=f28004x ABI=coffabi`).
    test_mod.addAnonymousImport("led_blink_coff", .{
        .root_source_file = b.path("examples/led_blink/f28004x/coff/led_blink.out"),
    });
    test_mod.addAnonymousImport("flash_program_f28004x_coff", .{
        .root_source_file = b.path("examples/flash_program/f28004x/coff/flash_program.out"),
    });
    // Linked for an application slot (`make -C examples/flash_blink APP_ORIGIN=0x088000`).
    test_mod.addAnonymousImport("flash_blink_slot_elf", .{
        .root_source_file = b.path("examples/flash_blink/slot/flash_blink.out"),
    });
    test_mod.addAnonymousImport("flash_blink_slot_hex", .{
        .root_source_file = b.path("examples/flash_blink/slot/flash_blink.hex"),
    });
    const test_filters = b.option([]const []const u8, "test-filter", "Run only the library tests whose name contains this text") orelse &.{};
    const mod_tests = b.addTest(.{
        .root_module = test_mod,
        .filters = test_filters,
        .test_runner = if (test_timing) .{ .path = b.path("tools/timed_test_runner.zig"), .mode = .simple } else null,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    // Builds the test executable without running it, e.g. when cross-compiling.
    const test_build_step = b.step("test-build", "Build the test executable without running it");
    test_build_step.dependOn(&mod_tests.step);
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

    // ISA sweep over the whole encoding space: `zig build isa-sweep [-- --cgt <dir>]`.
    const semantic_mod = b.createModule(.{ .root_source_file = b.path("tools/isa_semantic_table.zig") });
    const sweep_mod = b.createModule(.{
        .root_source_file = b.path("tools/isa_sweep.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .imports = &.{
            .{ .name = "decode", .module = decode_mod },
            .{ .name = "isa_semantic", .module = semantic_mod },
        },
    });
    const sweep_exe = b.addExecutable(.{ .name = "isa_sweep", .root_module = sweep_mod });
    const sweep_step = b.step("isa-sweep", "Report decoder coverage of the whole C28x encoding space against dis2000");
    const sweep_cmd = b.addRunArtifact(sweep_exe);
    sweep_cmd.setCwd(b.path("."));
    sweep_cmd.has_side_effects = true;
    sweep_cmd.addPassthruArgs();
    sweep_step.dependOn(&sweep_cmd.step);

    // Disassembler text against dis2000, on the ISA sweep objects: `zig build disasm-check`.
    const disasm_check_mod = b.createModule(.{
        .root_source_file = b.path("tools/disasm_check.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .imports = &.{.{ .name = "disasm", .module = b.createModule(.{ .root_source_file = b.path("src/disasm.zig") }) }},
    });
    const disasm_check_exe = b.addExecutable(.{ .name = "disasm_check", .root_module = disasm_check_mod });
    const disasm_check_step = b.step("disasm-check", "Compare the debugger's disassembly with dis2000 on the ISA sweep objects");
    const disasm_check_cmd = b.addRunArtifact(disasm_check_exe);
    disasm_check_cmd.setCwd(b.path("."));
    disasm_check_cmd.has_side_effects = true;
    disasm_check_cmd.addPassthruArgs();
    disasm_check_step.dependOn(&disasm_check_cmd.step);

    // Throughput benchmark, always optimized: `zig build bench [-- [--cycles <n>] <image.out>...]`.
    const bench_lib = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .imports = &.{ plugin_api_import, host_can_backend_import },
    });
    const bench_exe = b.addExecutable(.{
        .name = "bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/bench.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "c2kemu", .module = bench_lib }},
        }),
    });
    const bench_step = b.step("bench", "Report emulator throughput (MIPS) on the example images");
    const bench_cmd = b.addRunArtifact(bench_exe);
    bench_cmd.setCwd(b.path("."));
    bench_cmd.has_side_effects = true;
    bench_cmd.addPassthruArgs();
    bench_step.dependOn(&bench_cmd.step);

    // Ring benchmark, always optimized: `zig build ring-bench`.
    const ring_bench_exe = b.addExecutable(.{
        .name = "ring_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/ring_bench.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "c2kemu", .module = bench_lib }},
        }),
    });
    const ring_bench_step = b.step("ring-bench", "Report ring throughput (trace bus, two threads)");
    const ring_bench_cmd = b.addRunArtifact(ring_bench_exe);
    ring_bench_cmd.has_side_effects = true;
    ring_bench_step.dependOn(&ring_bench_cmd.step);

    // Plot decimation benchmark, always optimized: `zig build plot-bench`.
    const plot_bench_exe = b.addExecutable(.{
        .name = "plot_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/plot_bench.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "history", .module = b.createModule(.{
                .root_source_file = b.path("src/ui/history.zig"),
                .target = target,
                .optimize = .ReleaseFast,
            }) }},
        }),
    });
    const plot_bench_step = b.step("plot-bench", "Report plot decimation time (16 traces of 10 M samples)");
    const plot_bench_cmd = b.addRunArtifact(plot_bench_exe);
    plot_bench_cmd.has_side_effects = true;
    plot_bench_cmd.addPassthruArgs();
    plot_bench_step.dependOn(&plot_bench_cmd.step);

    const audit_tests = b.addTest(.{ .root_module = audit_mod });
    const run_audit_tests = b.addRunArtifact(audit_tests);
    run_audit_tests.has_side_effects = true;
    const run_sweep_tests = b.addRunArtifact(b.addTest(.{ .root_module = sweep_mod }));

    // Semantic table of the ISA sweep, run against the emulator's CPU.
    const semantic_tests_mod = b.createModule(.{
        .root_source_file = b.path("tools/isa_semantic_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "c2kemu", .module = mod }},
    });
    const run_semantic_tests = b.addRunArtifact(b.addTest(.{ .root_module = semantic_tests_mod }));
    run_sweep_tests.has_side_effects = true;

    // Test plugins of each language, built as `-Dplugin` builds them.
    const test_plugins = pluginRegistry(b, plugin_api, &.{
        b.path("plugins/test/registers.zig"),
        b.path("plugins/test/registers.c"),
        b.path("plugins/test/registers.cpp"),
        b.path("plugins/test/button.c"),
        b.path("plugins/test/analog.zig"),
        b.path("plugins/test/analog.c"),
        b.path("plugins/test/analog.cpp"),
        b.path("plugins/test/taps.zig"),
        b.path("plugins/test/taps.c"),
        b.path("plugins/test/taps.cpp"),
    }, target, optimize);
    const plugin_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("plugins/test/plugins_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "c2kemu", .module = mod },
            .{ .name = "plugin_registry", .module = test_plugins },
        },
    }) });
    const run_plugin_tests = b.addRunArtifact(plugin_tests);
    run_plugin_tests.has_side_effects = true;

    // EEPROM plugin against the `i2c_eeprom` firmware.
    const eeprom_plugin = pluginRegistry(b, plugin_api, &.{b.path("plugins/eeprom_24xx/eeprom_24xx.zig")}, target, optimize);
    const eeprom_test_mod = b.createModule(.{
        .root_source_file = b.path("plugins/eeprom_24xx/eeprom_24xx_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "c2kemu", .module = mod },
            .{ .name = "plugin_registry", .module = eeprom_plugin },
        },
    });
    eeprom_test_mod.addAnonymousImport("i2c_eeprom_elf", .{
        .root_source_file = b.path("examples/i2c_eeprom/i2c_eeprom.out"),
    });
    eeprom_test_mod.addAnonymousImport("i2c_eeprom_isr_elf", .{
        .root_source_file = b.path("examples/i2c_eeprom_isr/i2c_eeprom_isr.out"),
    });
    eeprom_test_mod.addAnonymousImport("i2c_repeat_elf", .{
        .root_source_file = b.path("examples/i2c_repeat/i2c_repeat.out"),
    });
    eeprom_test_mod.addAnonymousImport("i2c_repeat_f28004x_elf", .{
        .root_source_file = b.path("examples/i2c_repeat/f28004x/i2c_repeat.out"),
    });
    const run_eeprom_tests = b.addRunArtifact(b.addTest(.{ .root_module = eeprom_test_mod }));
    run_eeprom_tests.setCwd(b.path("."));
    run_eeprom_tests.has_side_effects = true;

    // Lockstep run mode, against the emulator executable with the test plant
    // plugin compiled in (optimized: the tests run `control_loop` for ms of
    // emulated time, with a round trip per grant).
    const plant_registry = pluginRegistry(b, plugin_api, &.{b.path("plugins/test/plant.zig")}, target, .ReleaseFast);
    const plant_exe = b.addExecutable(.{
        .name = "c2kemu_plant",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "c2kemu", .module = mod },
                .{ .name = "parser", .module = easycli },
                .{ .name = "plugin_registry", .module = plant_registry },
            },
        }),
    });
    // `control_loop` closed around the buck plant plugins (Zig and C), plus the EEPROM
    // it stores its settings in; optimized for the same reason.
    const buck_registry = pluginRegistry(b, plugin_api, &.{
        b.path("plugins/eeprom_24xx/eeprom_24xx.zig"),
        b.path("plugins/examples/buck_plant.zig"),
        b.path("plugins/examples/buck_plant.c"),
    }, target, .ReleaseFast);
    const buck_exe = b.addExecutable(.{
        .name = "c2kemu_buck",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "c2kemu", .module = mod },
                .{ .name = "parser", .module = easycli },
                .{ .name = "plugin_registry", .module = buck_registry },
            },
        }),
    });
    const buck_options = b.addOptions();
    buck_options.addOptionPath("emulator", buck_exe.getEmittedBin());
    const buck_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("plugins/examples/buck_plant_test.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    buck_tests.root_module.addOptions("build_options", buck_options);
    const run_buck_tests = b.addRunArtifact(buck_tests);
    run_buck_tests.setCwd(b.path("."));
    run_buck_tests.has_side_effects = true;

    // The model alone, without the emulator.
    const buck_model_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("plugins/examples/buck_plant.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{plugin_api_import},
    }) });
    const run_buck_model_tests = b.addRunArtifact(buck_model_tests);
    const buck_step = b.step("test-buck", "Run the buck plant example against control_loop");
    buck_step.dependOn(&run_buck_model_tests.step);
    buck_step.dependOn(&run_buck_tests.step);

    const lockstep_options = b.addOptions();
    lockstep_options.addOptionPath("emulator", plant_exe.getEmittedBin());
    const lockstep_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("plugins/test/lockstep_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "c2kemu", .module = mod }},
    }) });
    lockstep_tests.root_module.addOptions("build_options", lockstep_options);
    const run_lockstep_tests = b.addRunArtifact(lockstep_tests);
    run_lockstep_tests.setCwd(b.path("."));
    run_lockstep_tests.has_side_effects = true;
    const lockstep_step = b.step("test-lockstep", "Run the lockstep tests against the emulator executable");
    lockstep_step.dependOn(&run_lockstep_tests.step);

    // FMI 3 co-simulation FMU (`zig build fmu -Dfmu_firmware=... -Dfmu_board=...`).
    const fmu_library = b.addLibrary(.{
        .name = "c2k_fmu",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/fmu/fmi3.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "c2kemu", .module = mod }},
        }),
    });
    const run_fmu_tests = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/fmu/fmi3.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c2kemu", .module = mod }},
    }) }));
    const fmu_test_step = b.step("test-fmu", "Run the FMU engine tests");
    fmu_test_step.dependOn(&run_fmu_tests.step);
    const fmu_firmware = b.option(std.Build.LazyPath, "fmu_firmware", "FMU: firmware image of the device");
    const fmu_board = b.option(std.Build.LazyPath, "fmu_board", "FMU: board file with the [lockstep] bindings");
    const fmu_id = b.option([]const u8, "fmu_name", "FMU: model identifier, name of the library in the archive (default c2k_fmu)") orelse "c2k_fmu";
    const fmu_emulator_args = b.option(
        []const []const u8,
        "fmu_emulator_args",
        "FMU: extra emulator argument, one per occurrence (e.g. -Dfmu_emulator_args=--boot -Dfmu_emulator_args=app)",
    ) orelse &.{};
    const fmu_step = b.step("fmu", "Build the FMI 3 co-simulation FMU for the target (-Dfmu_firmware, -Dfmu_board; the packer runs on the build machine)");
    const fmu_pack = b.addExecutable(.{
        .name = "fmu_pack",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/fmu_pack.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "c2kemu", .module = mod }},
        }),
    });
    const fmu_platform = fmuPlatform(b, target.result);
    if (fmu_firmware != null and fmu_board != null) {
        // The emulator inside the FMU is `exe`: it carries the `-Dplugin` list.
        const fmu_file = addFmuPack(b, fmu_pack, fmu_library, exe, fmu_platform, fmu_id, fmu_firmware.?, fmu_board.?, fmu_emulator_args);
        fmu_step.dependOn(&b.addInstallFile(fmu_file, b.fmt("fmu/{s}.fmu", .{fmu_id})).step);
    }
    // `control_loop` needs its EEPROM plugin in the emulator and `--boot app`:
    // packs through the build, the probe runs that emulator with both.
    const fmu_options_pack = addFmuPack(b, fmu_pack, fmu_library, buck_exe, fmu_platform, "c2k_fmu_options", b.path("examples/control_loop/f28004x/control_loop.out"), b.path("examples/control_loop/board_fmu.toml"), &.{ "--boot", "app" });
    const fmu_pack_tests = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/fmu_pack.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "c2kemu", .module = mod }},
    }) }));

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_lockstep_tests.step);
    test_step.dependOn(&run_fmu_tests.step);
    test_step.dependOn(&fmu_pack_tests.step);
    test_step.dependOn(&b.addInstallFile(fmu_options_pack, "fmu/c2k_fmu_options.fmu").step);
    test_step.dependOn(&run_mod_tests.step);
    for ([_][]const u8{ "src/ui/layout.zig", "src/ui/layout_store.zig", "src/ui/panel_state.zig", "src/ui/layout_file.zig", "src/ui/availability.zig", "src/ui/history.zig", "src/ui/watch_data.zig", "src/ui/units.zig", "src/ui/view_rule.zig", "src/ui/watch_model.zig", "src/ui/synthetic.zig", "src/ui/lexer.zig", "src/ui/source_model.zig", "src/ui/debug_state.zig", "src/ui/flow_model.zig", "src/ui/memory_model.zig", "src/ui/console_log.zig", "src/ui/peripheral_model.zig", "src/ui/system_model.zig" }) |ui_test_file| {
        const ui_tests = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(ui_test_file),
            .target = target,
        }) }));
        test_step.dependOn(&ui_tests.step);
    }
    // UI models that use the emulator library.
    for ([_][]const u8{"src/ui/can_model.zig"}) |ui_test_file| {
        const ui_tests = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(ui_test_file),
            .target = target,
            .imports = &.{.{ .name = "c2kemu", .module = mod }},
        }) }));
        test_step.dependOn(&ui_tests.step);
    }
    test_step.dependOn(&run_audit_tests.step);
    test_step.dependOn(&run_sweep_tests.step);
    test_step.dependOn(&run_semantic_tests.step);
    test_step.dependOn(&run_plugin_tests.step);
    test_step.dependOn(&run_buck_model_tests.step);
    test_step.dependOn(&run_buck_tests.step);
    test_step.dependOn(&run_eeprom_tests.step);
}

/// Module listing the descriptors of the plugins in `sources`
/// (`descriptors: []const *const c2k_plugin.Plugin`), which it compiles:
/// * `.zig`: imported as a module, exporting `descriptor`;
/// * `.c`, `.cpp`: compiled with a unique `C2K_PLUGIN_ID`, which names the
///   descriptor symbol defined by `C2K_PLUGIN_DESCRIPTOR`.
/// Other files stop the build.
fn pluginRegistry(
    b: *std.Build,
    plugin_api: *std.Build.Module,
    sources: []const std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const Kind = enum { zig, c, cpp };
    var externs: []const u8 = "";
    var items: []const u8 = "";
    const kinds = b.allocator.alloc(Kind, sources.len) catch @panic("OOM");
    for (sources, kinds, 0..) |source, *kind, id| {
        const path = source.getDisplayName();
        const extension = std.fs.path.extension(path);
        kind.* = if (std.mem.eql(u8, extension, ".zig"))
            .zig
        else if (std.mem.eql(u8, extension, ".c"))
            .c
        else if (std.mem.eql(u8, extension, ".cpp"))
            .cpp
        else {
            std.log.err("-Dplugin={s}: expected a .zig, .c or .cpp file", .{path});
            std.process.exit(1);
        };
        switch (kind.*) {
            .zig => items = b.fmt("{s}    &@import(\"c2k_plugin_{d}\").descriptor,\n", .{ items, id }),
            .c, .cpp => {
                externs = b.fmt("{s}extern const c2k_plugin_descriptor_{d}: c2k_plugin.Plugin;\n", .{ externs, id });
                items = b.fmt("{s}    &c2k_plugin_descriptor_{d},\n", .{ items, id });
            },
        }
    }
    const source_text = b.fmt(
        \\//! Plugins compiled into the emulator, generated by build.zig.
        \\
        \\const c2k_plugin = @import("c2k_plugin");
        \\
        \\{s}
        \\pub const descriptors: []const *const c2k_plugin.Plugin = &.{{
        \\{s}}};
        \\
    , .{ externs, items });
    const files = b.addWriteFiles();
    const registry = b.createModule(.{
        .root_source_file = files.add("plugin_registry.zig", source_text),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "c2k_plugin", .module = plugin_api }},
    });
    registry.addIncludePath(b.path("include"));
    for (sources, kinds, 0..) |source, kind, id| switch (kind) {
        .zig => registry.addImport(b.fmt("c2k_plugin_{d}", .{id}), b.createModule(.{
            .root_source_file = source,
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "c2k_plugin", .module = plugin_api }},
        })),
        .c, .cpp => {
            registry.addCSourceFile(.{
                .file = source,
                .flags = &.{ b.fmt("-DC2K_PLUGIN_ID={d}", .{id}), if (kind == .cpp) "-std=c++20" else "-std=c11", "-ffp-contract=off" },
            });
            registry.link_libc = true;
            if (kind == .cpp) registry.link_libcpp = true;
        },
    };
    return registry;
}

/// Directory of `binaries/` an FMI 3 FMU keeps the binary of `target` in.
fn fmuPlatform(b: *std.Build, target: std.Target) []const u8 {
    const arch = switch (target.cpu.arch) {
        .x86_64 => "x86_64",
        .x86 => "x86",
        .aarch64 => "aarch64",
        else => @panic("no FMI 3 platform name for this architecture"),
    };
    const os = switch (target.os.tag) {
        .linux => "linux",
        .windows => "windows",
        .macos => "darwin",
        else => @panic("no FMI 3 platform name for this operating system"),
    };
    return b.fmt("{s}-{s}", .{ arch, os });
}

/// Runs the packer: the FMU archive of the library, the emulator, the firmware
/// and the board file, whose emulator command line gets `emulator_args` last.
fn addFmuPack(
    b: *std.Build,
    pack: *std.Build.Step.Compile,
    library: *std.Build.Step.Compile,
    emulator: *std.Build.Step.Compile,
    platform: []const u8,
    identifier: []const u8,
    firmware: std.Build.LazyPath,
    board: std.Build.LazyPath,
    emulator_args: []const []const u8,
) std.Build.LazyPath {
    const run_pack = b.addRunArtifact(pack);
    run_pack.addArg("--output");
    const fmu_file = run_pack.addOutputFileArg(b.fmt("{s}.fmu", .{identifier}));
    run_pack.addArgs(&.{ "--model-identifier", identifier });
    run_pack.addArg("--library");
    run_pack.addPrefixedFileArg(b.fmt("{s}=", .{platform}), library.getEmittedBin());
    run_pack.addArg("--emulator");
    run_pack.addPrefixedFileArg(b.fmt("{s}=", .{platform}), emulator.getEmittedBin());
    run_pack.addArg("--firmware");
    run_pack.addFileArg(firmware);
    run_pack.addArg("--board");
    run_pack.addFileArg(board);
    for (emulator_args) |argument| run_pack.addArgs(&.{ "--emulator-arg", argument });
    return fmu_file;
}
