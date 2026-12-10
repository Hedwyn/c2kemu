//! C2000 (C28x) emulator library: device descriptors, emulated memory,
//! peripheral models, device reset, program image loading (ELF, Intel hex),
//! persistent flash, CPU core, function call interception and the Flash API
//! model built on it, emulated time, trace bus and run probes, export backends,
//! virtual buses to off-chip devices, board files describing those devices.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

pub const memory = @import("memory.zig");
pub const device = @import("device/root.zig");
pub const mmio = @import("mmio.zig");
pub const timebase = @import("timebase.zig");
pub const clocks = @import("clocks.zig");
pub const watchdog = @import("watchdog.zig");
pub const cpu_timers = @import("cpu_timers.zig");
pub const pie = @import("pie.zig");
pub const epwm = @import("epwm.zig");
pub const adc = @import("adc.zig");
pub const cmpss = @import("cmpss.zig");
pub const dac = @import("dac.zig");
pub const analog = @import("analog.zig");
pub const nmi = @import("nmi.zig");
pub const dcc = @import("dcc.zig");
pub const devid = @import("devid.zig");
pub const spi = @import("spi.zig");
pub const fsi = @import("fsi.zig");
pub const trace = @import("trace.zig");
pub const data_backends = @import("data_backends/root.zig");
pub const gpio = @import("gpio.zig");
pub const gpio_input = @import("gpio_input.zig");
pub const pin_tap = @import("pin_tap.zig");
pub const can_network = @import("can_network.zig");
pub const can_kcd = @import("can_db/kcd.zig");
pub const ui_can = @import("ui_can.zig");
pub const flash = @import("flash.zig");
pub const reset = @import("reset.zig");
pub const peripherals = @import("peripherals.zig");
pub const coff = @import("coff.zig");
pub const elf = @import("elf.zig");
pub const dwarf_line = @import("debugger/dwarf/line.zig");
pub const dwarf_info = @import("debugger/dwarf/info.zig");
pub const dwarf_cfi = @import("debugger/dwarf/cfi.zig");
pub const dwarf_variables = @import("debugger/dwarf/variables.zig");
pub const unwind = @import("debugger/unwind.zig");
pub const debug_points = @import("debugger/points.zig");
pub const debug_history = @import("debugger/history.zig");
pub const register_map = @import("debugger/register_map.zig");
pub const debug_postmortem = @import("debugger/postmortem.zig");
pub const debug_control = @import("debugger/control.zig");
pub const debug_state = @import("debugger/state.zig");
pub const debug_program = @import("debugger/program.zig");
pub const debug_stepping = @import("debugger/stepping.zig");
pub const debug_expression = @import("debugger/expression.zig");
pub const debug_live_resolve = @import("debugger/live_resolve.zig");
pub const dap = @import("debugger/dap/root.zig");
pub const ihex = @import("ihex.zig");
pub const loader = @import("loader.zig");
pub const flash_image = @import("flash_image.zig");
pub const decode = @import("decode.zig");
pub const disasm = @import("disasm.zig");
pub const cpu = @import("cpu.zig");
pub const hooks = @import("hooks.zig");
pub const ti_otp = @import("ti_otp.zig");
pub const flash_api = @import("flash_api.zig");
pub const flash_api_f021 = @import("flash_api_f021.zig");
pub const flash_fsm = @import("flash_fsm.zig");
pub const probes = @import("probes.zig");
pub const live_watch = @import("live_watch.zig");
pub const plugin_signals = @import("plugin_signals.zig");
pub const analog_trace = @import("analog_trace.zig");
pub const util = @import("util/root.zig");
pub const affinity = @import("affinity.zig");
pub const run_registry = @import("run_registry.zig");
pub const pacing = @import("pacing.zig");
pub const wallclock = @import("wallclock.zig");
pub const vbus = @import("vbus/root.zig");
pub const lockstep = @import("lockstep/root.zig");
pub const ui_inputs = @import("ui_inputs.zig");
pub const ui_file = @import("ui_file.zig");
pub const board = @import("board/root.zig");
pub const system_graph = @import("board/system_graph.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("cpu_test.zig");
    _ = @import("peripherals_test.zig");
    _ = @import("rts_helpers.zig");
}
