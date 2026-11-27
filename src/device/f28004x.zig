//! F28004x (TMS320F28004x): memory map, flash layout and peripheral instances
//! of the two flash sizes, F280049 (two flash banks) and F280041 (one bank).
//!
//! @date: 11.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const memory = @import("../memory.zig");
const pie = @import("../pie.zig");
const device_mod = @import("root.zig");
const epwm_pins = @import("epwm_pins.zig");
const cmpss = @import("../cmpss.zig");

const Device = device_mod.Device;
const r = memory.mapRegion;
const instance = device_mod.instance;

pub const f280049: Device = make("F280049", &map_two_banks, 2, 0xFF, 6, 0x070594);
pub const f280041: Device = make("F280041", &map_one_bank, 1, 0xF7, 5, null);

/// Descriptor of the F28004x part with `bank_count` flash banks, PARTIDH.PARTNO
/// `part_no` (SPRS945 device identification table) and PARTIDL.FLASH_SIZE
/// encoding `flash_size` (6: 256 KB, 5: 128 KB). `legacy_offset_address` is where the
/// OTP holds the ADC offset trims read by older drivers, null if the OTP of the
/// part (0x400 words with one bank) does not reach it; a driver reading there
/// gets the erased words of the reserved upper half of the TI OTP frame.
fn make(comptime name: []const u8, comptime regions: []const memory.Region, comptime bank_count: u16, comptime part_no: u8, comptime flash_size: u8, comptime legacy_offset_address: ?memory.Address) Device {
    return .{
        .name = name,
        .regions = regions,
        // Banks of 16 sectors of 8 KB.
        .flash = .{ .start = 0x080000, .bank_count = bank_count, .sectors_per_bank = 16, .sector_words = 0x1000 },
        // Datasheet typ. values at 100 MHz (SPRS945): 150 us per 128 data
        // bits, 15 ms per 8 KB sector erase (< 25 write/erase cycles).
        .flash_timing = .{ .program_granule_words = 8, .program_granule_ps = 150_000_000, .erase_sector_ps = 15_000_000_000 },
        .flash_api = .f28004x_f021,
        // Start of flash bank 0.
        .flash_entry = 0x080000,
        // In TI OTP.
        .device_cal = 0x070282,
        .ti_otp = .{
            .key_address = 0x070280,
            .key = 0x7700,
            .offset_address = 0x070194,
            .legacy_offset_address = legacy_offset_address,
            .inl_address = 0x0701BF,
        },
        // TMU type 0 only, no fast integer division.
        .cpu_extensions = .empty,
        .peripherals = .{
            .identity = .{
                .devcfg = 0x05D000,
                .class_id = 0x01,
                // Piccolo single core.
                .family = 0x05,
                .part_no = part_no,
                .flash_size = flash_size,
                // No InstaSPIN.
                .partidl_extra = 2 << 13,
                .packages = &.{
                    .{ .name = "VQFN56", .pin_count = 0 },
                    .{ .name = "LQFP64-Q100", .pin_count = 1 },
                    .{ .name = "LQFP64", .pin_count = 2 },
                    .{ .name = "LQFP100", .pin_count = 5 },
                },
                .default_package = 3,
                // Revision B.
                .default_revid = 2,
                // CLB presence (DC21): none on the parts modelled.
                .dc21 = 0,
                // UID_UNIQUE.
                .uid = .{ .address = 0x0703CC, .words = 2 },
            },
            .cpu_timers = .{ 0x000C00, 0x000C08, 0x000C10 },
            .dccs = &.{0x05E700},
            .i2c = &.{instance("I2CA", 0x007300)},
            .mcan = &.{},
            .dcan = &.{ instance("CANA", 0x048000), instance("CANB", 0x04A000) },
            .spi = &.{ instance("SPIA", 0x006100), instance("SPIB", 0x006110) },
            .fsi_tx = &.{instance("FSITXA", 0x006600)},
            .fsi_rx = &.{instance("FSIRXA", 0x006680)},
            // Ports A, B and H (analog pins). GPIO23 is plain GPIO at mux
            // position 4 (position 0: DC-DC switch output, GPIO23_VSW).
            .epwm = .{ .modules = &epwm_modules, .pclkcr0 = 0x05D322, .sync = .chain, .pins = &epwm_pins.f28004x },
            .adc = .{
                .modules = &.{ instance("ADCA", 0x007400), instance("ADCB", 0x007480), instance("ADCC", 0x007500) },
                .result_bases = &.{ 0x000B00, 0x000B20, 0x000B40 },
                .variant = .f28004x,
                // Pins shared between channels, from the CMPSS input signal tables.
                .pin_groups = &.{ "A0/B15/C15", "A1/B7", "A2/B6", "A4/B8", "A10/B1/C10", "B2/C6", "B4/C8" },
            },
            .cmpss = .{
                .modules = &device_mod.cmpssModules(7, 0x005C80, 0x20),
                .inputs = &cmpss_inputs,
                .mux = 0x05D780,
                .xbar = 0x007A00,
            },
            .dac = .{
                .base = 0x005C00,
                .modules = &.{ .{ .name = "DACA", .index = 0 }, .{ .name = "DACB", .index = 1 } },
                // VDAC shares the pin of ADCINB3.
                .variant = .{ .syncsel_mask = 0xF0, .vdac_pin = "B3" },
            },
            .gpio = .{ .base = 0x007C00, .ports = 0x83, .extra_gpio_mux = &.{.{ .pin = 23, .position = 4 }} },
            .flash_ctrl = 0x05F800,
            .flash_ecc = 0x05FB00,
            .flash_semaphore = null,
            .lpmcr = 0x05D376,
            // C2000Ware `hw_ints.h`.
            .pie_routes = &(base_routes ++ device_mod.epwmRoutes(8) ++ device_mod.epwmTzRoutes(8) ++ device_mod.adcRoutes(3)),
            .variants = .{ .clocks = .f28004x, .reset = .f28004x, .watchdog = .f28004x, .dcc = .f28004x, .flash = .f28004x },
        },
        .default_preset = "LAUNCHXL-F280049C",
    };
}

/// Analog pins wired to the comparator inputs (SPRS945 pin attributes): HP0 to
/// HP4 by `CMPxHPMXSEL`/`CMPxLPMXSEL` value, HN0 and HN1 by `CMPxHNMXSEL`/
/// `CMPxLNMXSEL`. HP2 is the PGA output and HP4 has no ADC pin.
const cmpss_inputs = [7]cmpss.Inputs{
    .{ .positive = .{ "A2", "C0", null, "A3", null }, .negative = .{ "A3", "C0" } },
    .{ .positive = .{ "A4", "C1", null, "A5", null }, .negative = .{ "A5", "C1" } },
    .{ .positive = .{ "B2", "C2", null, "B3", null }, .negative = .{ "B3", "C2" } },
    .{ .positive = .{ "B4", "C3", null, null, null }, .negative = .{ null, "C3" } },
    .{ .positive = .{ "A6", "C4", null, null, null }, .negative = .{ null, "C4" } },
    .{ .positive = .{ "A8", "C5", null, "A9", null }, .negative = .{ "A9", "C5" } },
    .{ .positive = .{ "A10", "C14", null, "B0", null }, .negative = .{ "B0", "C14" } },
};

/// ePWM1 to ePWM8, 0x100 words apart.
const epwm_modules = device_mod.epwmModules(&.{ 0x4000, 0x4100, 0x4200, 0x4300, 0x4400, 0x4500, 0x4600, 0x4700 });

/// PIE routes other than the ePWM interrupts.
const base_routes = [_]pie.Route{
    .{ .source = .timer0, .group = 1, .channel = 7 },
    .{ .source = .wake, .group = 1, .channel = 8 },
    .{ .source = .{ .i2c = 0 }, .group = 8, .channel = 1 },
    .{ .source = .{ .i2c_fifo = 0 }, .group = 8, .channel = 2 },
    .{ .source = .{ .dcan0 = 0 }, .group = 9, .channel = 5 },
    .{ .source = .{ .dcan1 = 0 }, .group = 9, .channel = 6 },
    .{ .source = .{ .dcan0 = 1 }, .group = 9, .channel = 7 },
    .{ .source = .{ .dcan1 = 1 }, .group = 9, .channel = 8 },
};

/// Memory map of the F28004x part with `flash` banks and `otp_words` of DCSM
/// user OTP (one block per flash bank), sorted by address.
///
/// RAM blocks follow the device linker command files. Peripheral frames are the
/// union of the register blocks declared in C2000Ware's
/// `f28004x_headers_nonbios.cmd`, rounded out to `memory.page_words` granularity.
fn map(comptime otp_words: u23, comptime flash: []const memory.Region) [flash.len + 23]memory.Region {
    return .{
        r("RAMM0", 0x000000, 0x400, .ram),
        r("RAMM1", 0x000400, 0x400, .ram),
        // ADC results, CPU timers, PIE control and vector table, DMA, CLA1 registers.
        r("PERIPH_0800", 0x000800, 0xC80, .peripheral),
        // CLA1 to CPU and CPU to CLA1 message RAMs.
        r("CLA1_MSGRAM", 0x001480, 0x100, .ram),
        // CLA1 to DMA and DMA to CLA1 message RAMs.
        r("CLA1_DMA_MSGRAM", 0x001680, 0x100, .ram),
        // CLB, ePWM, eCAP, eQEP, CMPSS, DAC, PGA, SDFM, SPI, PMBus, FSI, LIN,
        // watchdog, SCI, I2C, ADC, XBARs, GPIO.
        r("PERIPH_3000", 0x003000, 0x5000, .peripheral),
        r("RAMLS0", 0x008000, 0x800, .ram),
        r("RAMLS1", 0x008800, 0x800, .ram),
        r("RAMLS2", 0x009000, 0x800, .ram),
        r("RAMLS3", 0x009800, 0x800, .ram),
        r("RAMLS4", 0x00A000, 0x800, .ram),
        r("RAMLS5", 0x00A800, 0x800, .ram),
        r("RAMLS6", 0x00B000, 0x800, .ram),
        r("RAMLS7", 0x00B800, 0x800, .ram),
        r("RAMGS0", 0x00C000, 0x2000, .ram),
        r("RAMGS1", 0x00E000, 0x2000, .ram),
        r("RAMGS2", 0x010000, 0x2000, .ram),
        r("RAMGS3", 0x012000, 0x2000, .ram),
        // DCAN A and B registers and message RAMs.
        r("PERIPH_48000", 0x048000, 0x4000, .peripheral),
        // Device configuration, system control, DCC, ERAD, DCSM, memory
        // config, flash controller.
        r("PERIPH_5D000", 0x05D000, 0x3000, .peripheral),
        // TI OTP frame, holds the device UID and Device_cal. The frame is two
        // banks long on every part: the upper bank of a one-bank part is
        // reserved and reads as erased words, since drivers read the ADC offset
        // trims there unconditionally (see `make`).
        r("TI_OTP", 0x070000, 0x800, .otp),
        // DCSM user OTP, zones 1 and 2.
        r("DCSM_OTP", 0x078000, otp_words, .otp),
    } ++ flash[0..flash.len].* ++ .{
        // Boot ROM; holds the reset vector at 0x3FFFC0. Contents not emulated yet.
        r("BOOT_ROM", 0x3F0000, 0x10000, .rom),
    };
}

/// F280049 memory map.
const map_two_banks = map(0x800, &.{
    r("FLASH_BANK0", 0x080000, 0x10000, .flash),
    r("FLASH_BANK1", 0x090000, 0x10000, .flash),
});
/// F280041 memory map.
const map_one_bank = map(0x400, &.{
    r("FLASH_BANK0", 0x080000, 0x10000, .flash),
});

comptime {
    memory.assertValidMap(&map_two_banks);
    memory.assertValidMap(&map_one_bank);
}
