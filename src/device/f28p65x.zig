//! F28P65x CPU1 (TMS320F28P65x): memory map, flash layout and peripheral
//! instances.
//!
//! @date: 11.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const memory = @import("../memory.zig");
const pie = @import("../pie.zig");
const Device = device_mod.Device;

const device_mod = @import("root.zig");
const epwm_pins = @import("epwm_pins.zig");

const r = memory.mapRegion;
const instance = device_mod.instance;

pub const device: Device = .{
    .name = "F28P65x",
    .regions = &cpu1_map,
    // 5 banks of 128 sectors of 2 KB.
    .flash = .{ .start = 0x080000, .bank_count = 5, .sectors_per_bank = 128, .sector_words = 0x400 },
    // Datasheet flash parameters: 62.5 µs per 128 data bits programmed, 15 ms
    // per sector erase (fewer than 25 write/erase cycles).
    .flash_timing = .{ .program_granule_words = 8, .program_granule_ps = 62_500_000, .erase_sector_ps = 15_000_000_000 },
    .flash_api = .f28p65x_v3,
    // Start of flash bank 0.
    .flash_entry = 0x080000,
    // In boot ROM.
    .device_cal = 0x3FAAE3,
    // TMU type 1 (TI project settings: --tmu_support=tmu1) and FINTDIV
    // (datasheet feature list).
    .cpu_extensions = .initMany(&.{ .tmu1, .idiv }),
    .peripherals = .{
        .identity = .{
            .devcfg = 0x05D000,
            .class_id = 0x08,
            .family = 0x05,
            // F28P650DK9 (PARTIDH.PARTNO 0xFF), 1280 KB of flash.
            .part_no = 0xFF,
            .flash_size = 7,
            .packages = &.{
                .{ .name = "QFP100", .pin_count = 0 },
                .{ .name = "QFP176", .pin_count = 1 },
                .{ .name = "BGA169", .pin_count = 2 },
                .{ .name = "BGA256", .pin_count = 3 },
            },
            .default_package = 1,
            // REVID is loaded from the flash trim sector by the boot ROM: die-specific.
            .default_revid = 0,
            // DCSM common UID_UNIQUE_31_0 and UID_UNIQUE_63_32.
            .uid = .{ .address = 0x05F0E8, .words = 4 },
        },
        .cpu_timers = .{ 0x000C00, 0x000C08, 0x000C10 },
        .dccs = &.{ 0x05E700, 0x05E740, 0x05E780 },
        .i2c = &.{ instance("I2CA", 0x007300), instance("I2CB", 0x007340) },
        .mcan = &.{ instance("MCANA", 0x059000), instance("MCANB", 0x05B000) },
        .dcan = &.{instance("CANA", 0x048000)},
        .spi = &.{ instance("SPIA", 0x006100), instance("SPIB", 0x006110), instance("SPIC", 0x006120), instance("SPID", 0x006130) },
        .fsi_tx = &.{ instance("FSITXA", 0x006600), instance("FSITXB", 0x006700) },
        .fsi_rx = &.{ instance("FSIRXA", 0x006680), instance("FSIRXB", 0x006780), instance("FSIRXC", 0x006880), instance("FSIRXD", 0x006980) },
        // Ports A to H.
        .epwm = .{ .modules = &epwm_modules, .pclkcr0 = 0x05D310, .sync = .select, .pins = &epwm_pins.f28p65x },
        .adc = .{
            .modules = &.{ instance("ADCA", 0x007400), instance("ADCB", 0x007500), instance("ADCC", 0x007600) },
            .result_bases = &.{ 0x000A00, 0x000A80, 0x000B00 },
            .variant = .f28p65x,
            // Pins shared between channels, from the CMPSS input signal tables.
            .pin_groups = &.{ "A14/B14/C14", "A15/B15/C15" },
        },
        .dac = .{
            .base = 0x005C00,
            // DACA at 0x5C00, DACC at 0x5C20.
            .modules = &.{ .{ .name = "DACA", .index = 0 }, .{ .name = "DACC", .index = 2 } },
            // VDAC shares the pin of ADCINB0.
            .variant = .{ .syncsel_mask = 0x1F0, .vdac_pin = "B0" },
        },
        .gpio = .{ .base = 0x007C00, .ports = 0xFF },
        .flash_ctrl = 0x05F800,
        .flash_ecc = 0x05FB00,
        // In the IPC_CPUXTOCPUX frame (0x5CE00).
        .flash_semaphore = 0x05CE24,
        .lpmcr = 0x05D366,
        // C2000Ware `hw_ints.h`.
        .pie_routes = &(base_routes ++ device_mod.epwmRoutes(16) ++ epwm_17_18_routes ++ device_mod.adcRoutes(3)),
        .variants = .{ .clocks = .f28p65x, .reset = .f28p65x, .watchdog = .f28p65x, .dcc = .f28p65x, .flash = .f28p65x },
    },
    .default_preset = "LAUNCHXL-F28P65X",
};

/// ePWM1 to ePWM16 (0x200 words apart, in two blocks), then ePWM17 and ePWM18.
const epwm_modules = device_mod.epwmModules(&.{
    0x3000, 0x3200, 0x3400, 0x3600, 0x3800, 0x3A00, 0x3C00, 0x3E00,
    0x4000, 0x4200, 0x4400, 0x4600, 0x4800, 0x4A00, 0x4C00, 0x4E00,
    0x2C00, 0x2E00,
});

/// ePWM17 and ePWM18 interrupts, outside the group 3 numbering.
const epwm_17_18_routes = [_]pie.Route{
    .{ .source = .{ .epwm = 16 }, .group = 9, .channel = 7 },
    .{ .source = .{ .epwm = 17 }, .group = 9, .channel = 8 },
};

/// PIE routes other than ePWM1 to ePWM16 interrupts.
const base_routes = [_]pie.Route{
    .{ .source = .timer0, .group = 1, .channel = 7 },
    .{ .source = .wake, .group = 1, .channel = 8 },
    .{ .source = .{ .i2c = 0 }, .group = 8, .channel = 1 },
    .{ .source = .{ .i2c_fifo = 0 }, .group = 8, .channel = 2 },
    .{ .source = .{ .i2c = 1 }, .group = 8, .channel = 3 },
    .{ .source = .{ .i2c_fifo = 1 }, .group = 8, .channel = 4 },
    .{ .source = .{ .dcan0 = 0 }, .group = 9, .channel = 5 },
    .{ .source = .{ .dcan1 = 0 }, .group = 9, .channel = 6 },
    .{ .source = .{ .mcan0 = 0 }, .group = 9, .channel = 9 },
    .{ .source = .{ .mcan1 = 0 }, .group = 9, .channel = 10 },
    .{ .source = .{ .mcan0 = 1 }, .group = 11, .channel = 9 },
    .{ .source = .{ .mcan1 = 1 }, .group = 11, .channel = 10 },
};

/// F28P65x CPU1 memory map, sorted by address.
///
/// RAM and flash blocks follow the device linker command files. Peripheral frames
/// are the union of the register blocks declared in C2000Ware's
/// `f28p65x_headers_nonBIOS_cpu1.cmd`, rounded out to `memory.page_words` granularity.
const cpu1_map = [_]memory.Region{
    r("RAMM0", 0x000000, 0x400, .ram),
    r("RAMM1", 0x000400, 0x400, .ram),
    // ADC results, CPU timers, PIE control and vector table, DMA, CLA1 registers.
    r("PERIPH_0800", 0x000800, 0xC80, .peripheral),
    // CLA1 to CPU and CPU to CLA1 message RAMs.
    r("CLA1_MSGRAM", 0x001480, 0x100, .ram),
    // CLA1 to DMA and DMA to CLA1 message RAMs.
    r("CLA1_DMA_MSGRAM", 0x001680, 0x100, .ram),
    // CLB, ePWM, eQEP, eCAP, CMPSS, DAC, SDFM, SPI, FSI, LIN, watchdog, SCI, I2C,
    // ADC, XBARs, GPIO.
    r("PERIPH_2000", 0x002000, 0x6000, .peripheral),
    r("RAMLS0", 0x008000, 0x800, .ram),
    r("RAMLS1", 0x008800, 0x800, .ram),
    r("RAMLS2", 0x009000, 0x800, .ram),
    r("RAMLS3", 0x009800, 0x800, .ram),
    r("RAMLS4", 0x00A000, 0x800, .ram),
    r("RAMLS5", 0x00A800, 0x800, .ram),
    r("RAMLS6", 0x00B000, 0x800, .ram),
    r("RAMLS7", 0x00B800, 0x800, .ram),
    r("RAMD0", 0x00C000, 0x2000, .ram),
    r("RAMD1", 0x00E000, 0x2000, .ram),
    r("RAMGS0", 0x010000, 0x2000, .ram),
    r("RAMGS1", 0x012000, 0x2000, .ram),
    r("RAMGS2", 0x014000, 0x2000, .ram),
    r("RAMGS3", 0x016000, 0x2000, .ram),
    r("RAMGS4", 0x018000, 0x2000, .ram),
    r("RAMD2", 0x01A000, 0x2000, .ram),
    r("RAMD3", 0x01C000, 0x2000, .ram),
    r("RAMD4", 0x01E000, 0x2000, .ram),
    r("RAMD5", 0x020000, 0x2000, .ram),
    r("RAMLS8", 0x022000, 0x2000, .ram),
    r("RAMLS9", 0x024000, 0x2000, .ram),
    r("CPU1TOCPU2_MSGRAM", 0x03A000, 0x400, .ram),
    r("CPU2TOCPU1_MSGRAM", 0x03B000, 0x400, .ram),
    // AES.
    r("PERIPH_42000", 0x042000, 0x1000, .peripheral),
    // EMIF1, DCAN A registers, CAN message RAMs.
    r("PERIPH_47000", 0x047000, 0x5000, .peripheral),
    // EtherCAT SS, MCAN A/B, IPC, system control, DCC, ERAD, DCSM, memory config,
    // flash controller.
    r("PERIPH_57E00", 0x057E00, 0x8800, .peripheral),
    // UART A/B.
    r("PERIPH_6A000", 0x06A000, 0x1000, .peripheral),
    // TI OTP, holds the device UID.
    r("TI_OTP", 0x072000, 0x600, .otp),
    // DCSM user OTP, zones 1 and 2.
    r("DCSM_OTP", 0x078000, 0x400, .otp),
    r("FLASH_BANK0", 0x080000, 0x20000, .flash),
    r("FLASH_BANK1", 0x0A0000, 0x20000, .flash),
    r("FLASH_BANK2", 0x0C0000, 0x20000, .flash),
    r("FLASH_BANK3", 0x0E0000, 0x20000, .flash),
    r("FLASH_BANK4", 0x100000, 0x20000, .flash),
    // Secure ROM + boot ROM; holds the reset vector at 0x3FFFC0. Contents not emulated yet.
    r("BOOT_ROM", 0x3F0000, 0x10000, .rom),
};
comptime {
    memory.assertValidMap(&cpu1_map);
}
