//! C28x CPU core: register file, addressing modes and instruction execution.
//!
//! Executes one instruction per `step`, against an emulated `Memory`, and keeps
//! the elapsed cycle count. Timing is instruction-cycle accurate as documented
//! in the C28x instruction set reference, assuming zero-wait-state memory: no
//! pipeline model, so the delay slots of FPU instructions cost nothing extra
//! (FPU instructions count 1 cycle each).
//!
//! Scope is the instruction subset of `decode.zig`. TMU results are the
//! correctly rounded value of the function, not the hardware algorithm. Not
//! modelled yet: C2xLP addressing (AMODE = 1, PAGE0 = 1), C27x object mode
//! (OBJMODE = 0, always decoded as C28x), EALLOW protection.
//!
//! Maskable interrupts (IFR & IER with INTM clear) are taken between
//! instructions, never between RPT and the instruction it repeats: requests of
//! the PIE are collected into IFR, the context saved on the stack and the
//! vector fetched through the PIE (`enterInterrupt`); IRET restores the
//! context. The NMI (requested by the NMI module through the PIE) is taken the
//! same way whatever INTM. Interrupt state is only looked at when it may have changed (an
//! IFR, IER or INTM write, a device that ran or was accessed), through the
//! same `attention` path as repeat blocks and resets. Illegal opcodes 0x0000
//! and 0xFFFF, register operands of the C2xLP data moves (`DMOV`, `MOVAD`,
//! `MOVDL`, `XMACD`) and instructions of extensions the device lacks
//! (`extensions`), trap through vector 19. IDLE waits for an enabled interrupt by
//! moving emulated time from one device state change to the next
//! (`executeIdle`).
//!
//! `step` runs one instruction through the decode cache. `run` decodes straight-line code once into blocks,
//! one handler per instruction specialised at compile time for its operation (and addressing mode for the most
//! frequent ones), and jumps from handler to handler (tail calls where the backend has them). A block ends at
//! a branch, an RPT without a repeatable instruction after it, RPTB, ESTOP0/ESTOP1, a hook, the end of its page, or as
//! soon as a device state change is due, a device is accessed or decoded code is overwritten: instruction,
//! cycle and device-access timing are the same as `step`'s. RPTB loops and instructions following an RPT that
//! was cut off are stepped, as IDLE.
//!
//! Hooked functions (`hooks.zig`) are not executed: their handler runs when PC
//! reaches their entry point.
//!
//! Debugger breakpoints and watchpoints (`debugger/points.zig`) cost nothing on
//! the fast paths: a breakpoint address decodes to a `.breakpoint` instruction
//! (only looked up on decode-cache misses), watched pages leave the memory fast
//! path. Both stop the CPU through `Memory.debug_halt`, looked at in
//! `finishSlow`; `run` and `step` then return `.debug_halt`. So do the
//! exceptions the debugger catches (`Memory.catch_exceptions`), on their own
//! cold paths: illegal-instruction trap and NMI once entered, watchdog resets
//! before they happen (`held_reset`).
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const builtin = @import("builtin");
const memory = @import("memory.zig");
const decode_mod = @import("decode.zig");
const reset_mod = @import("reset.zig");
const hooks_mod = @import("hooks.zig");
const rts = @import("rts_helpers.zig");
const pie_mod = @import("pie.zig");
const trace = @import("trace.zig");
const points = @import("debugger/points.zig");
const history_mod = @import("debugger/history.zig");

const Memory = memory.Memory;
const Address = memory.Address;
const Instruction = decode_mod.Instruction;
const Op = decode_mod.Op;

pub const Error = error{
    /// Addressing modes outside the C28x indirect/direct set (C2xLP modes, or
    /// AMODE/PAGE0 set), or a register mode invalid for the operand size.
    UnsupportedAddressingMode,
    /// The handler of a hooked function failed, see `hooks.Table.failure`.
    HookFailed,
    /// Interrupt vector in the boot ROM (VMAP = 1 with the PIE disabled), which
    /// is not emulated. See `Cpu.vector_fault`.
    InterruptVectorUnavailable,
    /// Interrupt vector null or outside executable memory. See `Cpu.vector_fault`.
    InvalidInterruptVector,
    /// Execution reached TI OTP code that is not hooked, see `Cpu.ti_otp_region`.
    /// The address is the PC.
    TiOtpRoutineNotModelled,
    /// Illegal-instruction trap (ITRAP0, ITRAP1) without a usable vector 19.
    /// See `Cpu.vector_fault`.
    IllegalInstruction,
    /// IDLE with LPMCR selecting STANDBY or HALT, which are not modelled.
    UnsupportedLowPowerMode,
    /// IN, OUT or UOUT: the I/O space only exists on devices with an external
    /// memory interface (XINTF), none of the supported ones.
    IoSpaceUnavailable,
} || memory.Error;

/// Interrupt whose vector could not be used, reported with
/// `error.InterruptVectorUnavailable` or `error.InvalidInterruptVector`.
pub const VectorFault = struct {
    /// CPU vector number (INT1 to INT12 through the PIE channels when the PIE
    /// is enabled).
    vector: u5,
    /// Where the vector was read, null when it was not (boot ROM).
    address: ?Address,
    /// Vector read at `address`.
    isr: u32 = 0,

    pub fn format(self: VectorFault, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const at = self.address orelse
            return writer.print("interrupt vector {d}: in the boot ROM (PIE disabled, ENPIE = 0), which is not emulated", .{self.vector});
        try writer.print("interrupt vector {d} read at 0x{x:0>6}: 0x{x:0>6} is not executable", .{ self.vector, at, self.isr });
    }
};

/// IFR / IER bit of RTOSINT, the highest-priority maskable interrupt. The
/// other bits rank by bit number, INT1 (bit 0) first, DLOGINT (bit 14) last.
const rtosint_bit: u16 = 1 << 15;
/// Cycles from the interrupt flag to the first instruction of its ISR, at
/// least 14 SYSCLK cycles (device TRMs, zero-wait-state memory).
pub const interrupt_latency = 14;
/// Cycles of INTR, TRAP and IRET.
const software_interrupt_cycles = 8;
/// CPU vector of the illegal-instruction trap (ILLEGAL).
pub const illegal_vector = 19;
/// Cycles of IDLE, up to the low-power state.
const idle_cycles = 5;
/// Longest jump of emulated time in one IDLE step, when neither a device
/// change nor the cycle budget bounds it.
const max_idle_wait: u64 = 1 << 32;

/// RB (repeat block register) fields: RAS (RA saved by interrupt entry), RA
/// (block active), RSIZE (block size, bits 29:23), RE (low 7 bits of the
/// block's end address, bits 22:16), RC (repetitions left, bits 15:0).
pub const rb_ras: u32 = 1 << 31;
pub const rb_ra: u32 = 1 << 30;

/// Status register 0: flags and arithmetic modes.
pub const St0 = packed struct(u16) {
    sxm: bool = false,
    ovm: bool = false,
    tc: bool = false,
    c: bool = false,
    z: bool = false,
    n: bool = false,
    v: bool = false,
    /// Product shift mode, see `Cpu.productShifted`.
    pm: u3 = 0,
    /// Overflow counter.
    ovc: i6 = 0,
};

/// Status register 1: CPU modes.
pub const St1 = packed struct(u16) {
    intm: bool = true,
    dbgm: bool = true,
    page0: bool = false,
    vmap: bool = true,
    spa: bool = false,
    loop: bool = false,
    eallow: bool = false,
    idlestat: bool = false,
    amode: bool = false,
    objmode: bool = false,
    /// C2xLP CNF bit: set and cleared by SETC/CLRC CNF, no effect on C28x.
    cnf: bool = false,
    m0m1map: bool = true,
    xf: bool = false,
    arp: u3 = 0,
};

/// FPU status register (STF).
pub const Stf = packed struct(u32) {
    lvf: bool = false,
    luf: bool = false,
    nf: bool = false,
    zf: bool = false,
    ni: bool = false,
    zi: bool = false,
    tf: bool = false,
    _reserved0: u2 = 0,
    rndf32: bool = false,
    rndf64: bool = false,
    _reserved1: u20 = 0,
    shdws: bool = false,
};

/// Repeat block set up by RPTB: when execution falls through to `end`, it
/// branches back to `start` (no cycle cost) until `count` runs out.
pub const RepeatBlock = struct {
    start: Address,
    end: Address,
    /// Repetitions left after the current pass.
    count: u16,
};

/// Why `step` returned without error.
pub const Event = enum(u2) {
    none,
    /// ESTOP0 / ESTOP1 software breakpoint. PC already points past it, so execution can
    /// be resumed.
    software_breakpoint,
    /// Stopped for the debugger: `Memory.debug_halt` holds the reason.
    debug_halt,
};

/// The `Event` an instruction ends with: a single bit, packed in `Outcome`.
/// Same ordinals as `Event`.
const InstrEvent = enum(u1) { none, software_breakpoint };

inline fn eventOf(event: InstrEvent) Event {
    return @enumFromInt(@intFromEnum(event));
}

/// 16-bit register reachable through a loc16 register addressing mode.
const Reg16 = enum { ar0, ar1, ar2, ar3, ar4, ar5, ar6, ar7, ah, al, ph, pl, th, sp };
/// 32-bit register reachable through a loc32 register addressing mode.
const Reg32 = enum { xar0, xar1, xar2, xar3, xar4, xar5, xar6, xar7, acc, p, xt };

/// Resolved loc16/loc32 operand.
const Operand = union(enum) {
    mem: Address,
    reg16: Reg16,
    reg32: Reg32,

    fn isAx(self: Operand) bool {
        return self == .reg16 and (self.reg16 == .ah or self.reg16 == .al);
    }

    fn isAcc(self: Operand) bool {
        return self == .reg32 and self.reg32 == .acc;
    }
};

const Width = enum { w16, w32 };

/// Entry of the decode cache: the instruction decoded at `pc`, valid while the
/// page it was fetched from still has generation `gen` (see
/// `Memory.codeGeneration`). A hooked function entry holds a `.hook`
/// instruction with the hook index as immediate.
const DecodedEntry = struct {
    /// `invalid_pc` while empty or when the instruction cannot be cached.
    pc: u32 = invalid_pc,
    gen: u32 = 0,
    instr: Instruction = .{ .op = .nop },

    const invalid_pc = std.math.maxInt(u32);
};

/// Decode cache size, in entries (direct-mapped, see `cacheIndex`). A power of two.
const decode_cache_len = 16384;

/// Block cache size, in entries (direct-mapped, see `cacheIndex`). A power of
/// two. Blocks also start where execution resumes after an interrupt or a
/// device sync, mid-way through others: a busy application needs tens of
/// thousands of entries, or blocks keep evicting each other.
const block_cache_len = 65536;
/// Instructions of the block cache, shared by all blocks. The cache is flushed when full.
const block_pool_len = 65536;

/// Cache slot of `pc`: a multiplicative hash, so that code at a fixed distance
/// (a RAM copy of flash code, power-of-two section layouts) does not share a slot
/// and evict each other on every call, as the PC low bits alone would.
inline fn cacheIndex(pc: Address, comptime len: u32) usize {
    const shift: u5 = @intCast(@as(u32, 32) - @as(u32, std.math.log2_int(u32, len)));
    const wide: u32 = pc;
    return (wide *% 0x9E37_79B1) >> shift;
}

/// Block cache counters (cold paths), reported by `--stats`.
pub const BlockStats = struct {
    /// Blocks decoded.
    builds: u64 = 0,
    /// Of which replaced a block of the same PC made stale (page written, breakpoints changed).
    stale: u64 = 0,
    /// Of which replaced a block of another PC (conflict or capacity).
    conflicts: u64 = 0,
    /// Whole-pool flushes.
    flushes: u64 = 0,
};
/// Longest block, in instructions.
const block_max_len = 32;

/// Runs one instruction of a block, then the following ones (see `Cpu.run`).
/// `now` is the elapsed cycle count at the start of the instruction `ops[0]`.
const Handler = *const fn (*Cpu, [*]const BlockOp, u64) BlockExit;

/// How a handler calls the next one: a jump where the backend supports it,
/// else a plain call (the depth is bounded by `block_max_len`).
const next_call: std.builtin.CallModifier = if (builtin.zig_backend == .stage2_llvm) .always_tail else .auto;

/// What a block returns. A scalar: an error union would be returned through
/// memory, which tail calls cannot do. The error itself is in `Cpu.block_error`.
const BlockExit = enum(u2) { none, software_breakpoint, failed };

/// Addressing-mode classes handlers of the hot instructions are specialised for.
const LocClass = enum {
    /// Any loc16/loc32 byte, decoded at run time.
    any,
    /// `@6bit`
    direct,
    /// `*-SP[6bit]`
    sp_rel,
    /// `*+XARn[3bit]`
    xar_offset,
    /// `*+XARn[AR0]`, `*+XARn[AR1]`
    xar_indexed,
    /// `@ARn` (loc16), `@XARn` (loc32)
    xar_reg,
    /// `@AL` (loc16), `@ACC` (loc32)
    acc_reg,

    fn of(loc: u8) LocClass {
        return switch (loc >> 6) {
            0b00 => .direct,
            0b01 => .sp_rel,
            0b11 => .xar_offset,
            else => switch (loc >> 3) {
                0b10_010, 0b10_011 => .xar_indexed,
                0b10_100 => .xar_reg,
                else => if (loc == 0xA9) .acc_reg else .any,
            },
        };
    }
};

/// How a block op runs its instruction.
const BlockKind = enum {
    plain,
    /// `RPT` followed in the block by the instruction it repeats: unlike
    /// `plain`, it does not end the block.
    repeat_prefix,
    /// The instruction after `repeat_prefix`: runs all its repetitions.
    repeated,
};

/// Instruction of a decoded block, with the handler specialised for its operation.
const BlockOp = struct {
    handler: Handler,
    pc: Address,
    /// Position in the block.
    index: u16,
    instr: Instruction,
};

/// Entry of the block cache: the block starting at `pc`, valid while the page
/// holding it still has generation `gen`.
const BlockEntry = struct {
    /// `invalid_pc` while empty.
    pc: u32 = invalid_pc,
    gen: u32 = 0,
    /// Index in the pool of the first `BlockOp`.
    first: u32 = 0,
    /// Number of ops, 0 when the instruction at `pc` cannot be run in a block.
    len: u32 = 0,

    const invalid_pc = std.math.maxInt(u32);
};

pub const Cpu = struct {
    mem: *Memory,
    /// `mem`'s page generations, kept here to save a dereference per instruction.
    page_gens: *const [memory.page_count]u32,
    /// Where execution starts after a device reset.
    entry: Address,
    /// Source of device reset requests, polled after every instruction. Without
    /// it, resets only happen through `reset`.
    reset_controller: ?*reset_mod.Controller = null,
    /// Functions run by handlers instead of their code, see `attachHooks`.
    hooks: ?*hooks_mod.Table = null,
    /// TI OTP region whose code is not emulated: executing an address of it
    /// that is not hooked fails with `error.TiOtpRoutineNotModelled`.
    ti_otp_region: ?memory.Region = null,
    /// Debugger breakpoints, see `setBreakpoints`.
    breakpoints: ?*const points.Breakpoints = null,
    /// Compiler run-time support routines run natively (`rts_helpers.zig`),
    /// see `setNativeRoutines`.
    native_routines: bool = true,
    rts_matches: rts.Matches = .{},
    /// Stop before executing a zero word (an ITRAP0 no program means to run:
    /// execution fell into cleared memory), see `Halt.null_exec`.
    null_exec: bool = false,
    /// Control-flow history, see `enableHistory`.
    history: ?*history_mod.History = null,
    /// Breakpoint address decoded as the instruction it stands in for, while
    /// `stepBypassing` executes it.
    bypass_pc: ?Address = null,
    /// Source of interrupt requests, collected into IFR after an instruction
    /// during which a device ran or was accessed.
    pie: ?*pie_mod.Pie = null,

    acc: u32 = 0,
    p: u32 = 0,
    /// T is the high half.
    xt: u32 = 0,
    xar: [8]u32 = @splat(0),
    pc: Address = 0,
    rpc: Address = 0,
    sp: u16 = 0x400,
    dp: u16 = 0,
    st0: St0 = .{},
    st1: St1 = .{},
    ier: u16 = 0,
    ifr: u16 = 0,
    dbgier: u16 = 0,

    /// FPU result registers R0H..R7H, as raw IEEE-754 single-precision bits.
    rh: [8]u32 = @splat(0),
    /// FPU64 low halves R0L..R7L: Ra = RaH:RaL holds a double or a 64-bit integer.
    rl: [8]u32 = @splat(0),
    stf: Stf = .{},
    /// Shadow register set of R0H..R7H and STF, written by SAVE and read back
    /// by RESTORE.
    rh_shadow: [8]u32 = @splat(0),
    stf_shadow: Stf = .{},
    /// CRC unit (VCRC) result register, right-justified for polynomials under
    /// 32 bits.
    vcrc: u32 = 0,
    /// Polynomial of the configurable CRC instructions (`VCRCL` / `VCRCH`),
    /// right-justified, without its implicit top bit.
    vcrcpoly: u32 = 0,
    /// Data size (DSIZE, bits 2:0) and polynomial size (PSIZE, bits 20:16), both
    /// minus one, of the configurable CRC instructions.
    vcrcsize: u32 = 0,
    /// VSTATUS.CRCMSGFLIP (bit 31, the only VSTATUS bit of the CRC unit): message
    /// bits taken least significant first.
    crcmsgflip: bool = false,

    /// Remaining repeat count loaded by RPT, applied to the next instruction.
    rptc: ?u16 = null,
    /// Index of the current execution of a repeated instruction (0 for the
    /// first one). PREAD/PWRITE offset their program address by it.
    rpt_index: u16 = 0,
    /// Repeat block armed by RPTB (RB.RA set).
    rptb: ?RepeatBlock = null,
    /// RB register (see `rb_ras`) with RA clear, while no block is active.
    /// While `rptb` is, only its RAS bit is used: the other fields come from
    /// `rptb` (`rbValue`). A block interrupted by an ISR is kept here (RAS)
    /// and resumed by IRET.
    rb: u32 = 0,
    /// Stopped in IDLE, PC on it, until an interrupt enabled in IER is pending.
    idle_waiting: bool = false,
    /// Address of LPMCR, whose low-power mode IDLE enters. Unchecked when null.
    lpmcr: ?Address = null,
    /// Cycle count `run` / `runUntil` stops at: bounds the time an IDLE skips.
    cycle_limit: u64 = std.math.maxInt(u64),
    /// Run RPT-repeated instructions through native kernels when possible.
    /// Cleared by tests to get the per-step reference behaviour.
    rpt_kernels: bool = true,
    /// Optional instruction set extensions of the device; instructions of the
    /// others are illegal instructions.
    extensions: decode_mod.Extensions = .full,
    /// Watchdog reset held by a caught `.watchdog_reset`, applied by
    /// `releaseHeldReset` when execution resumes.
    held_reset: ?reset_mod.Cause = null,

    /// Elapsed CPU cycles.
    cycles: u64 = 0,
    /// Set while something must be looked at after every instruction: an armed
    /// repeat block, a reset request that may have been posted from outside
    /// the devices, a change of IFR, IER or INTM, an interrupt deferred by RPT
    /// (see `finishSlow`).
    attention: bool = false,
    /// Nesting depth of interrupt service routines: entries minus IRETs.
    int_depth: u8 = 0,
    /// Last vector taken, published as `cpu.int_vector`.
    int_vector: u5 = 0,
    /// Interrupt that stopped execution, see `VectorFault`.
    vector_fault: ?VectorFault = null,
    /// Bus `cpu.int_vector` and `cpu.int_depth` are published on.
    trace: ?*trace.Bus = null,
    int_vector_signal: trace.SignalId = 0,
    int_depth_signal: trace.SignalId = 0,
    /// Recently decoded instructions. An entry is only used while the memory
    /// generation of its page is unchanged, so self-modifying code, code
    /// copied to RAM and flash programming need no explicit invalidation.
    decode_cache: [decode_cache_len]DecodedEntry = @splat(.{}),
    /// Executed instructions, each repetition of an RPT-repeated instruction
    /// included. Kept across device resets, as `cycles`.
    instructions: u64 = 0,
    /// Decoded blocks of straight-line code, run by `run` through one handler
    /// per instruction. Valid as `decode_cache` entries are.
    block_table: [block_cache_len]BlockEntry = @splat(.{}),
    block_pool: [block_pool_len]BlockOp = undefined,
    block_pool_used: u32 = 0,
    block_stats: BlockStats = .{},
    /// `cycles` minus `mem.elapsed` while a block runs.
    clock_delta: u64 = 0,
    /// The error that ended the last block, when it returned `.failed`.
    block_error: Error = error.IllegalInstruction,

    /// CPU in its reset state (register values from the C28x reference), about
    /// to execute from `entry`.
    pub fn init(mem: *Memory, entry: Address) Cpu {
        return .{ .mem = mem, .page_gens = mem.page_gen, .entry = entry, .pc = entry };
    }

    /// Device reset: memory and devices reset for the kind of `cause` (see
    /// `Memory.reset`), the cause recorded by the reset controller, CPU
    /// registers back to their reset state and execution restarting from
    /// `entry`. The cycle count goes on.
    pub fn reset(self: *Cpu, cause: reset_mod.Cause) void {
        // Recorded first: the controller's `cpu.reset` pulse is scheduled by
        // the memory reset.
        if (self.reset_controller) |ctl| ctl.record(cause);
        self.mem.reset(cause.kind());
        const int_depth = self.int_depth;
        self.* = .{
            .mem = self.mem,
            .page_gens = self.page_gens,
            .entry = self.entry,
            .reset_controller = self.reset_controller,
            .hooks = self.hooks,
            .ti_otp_region = self.ti_otp_region,
            .breakpoints = self.breakpoints,
            .native_routines = self.native_routines,
            .history = self.history,
            .null_exec = self.null_exec,
            .pie = self.pie,
            .lpmcr = self.lpmcr,
            .extensions = self.extensions,
            .cycle_limit = self.cycle_limit,
            .pc = self.entry,
            .cycles = self.cycles,
            .instructions = self.instructions,
            .trace = self.trace,
            .int_vector_signal = self.int_vector_signal,
            .int_depth_signal = self.int_depth_signal,
            .int_vector = self.int_vector,
        };
        if (int_depth != 0) if (self.trace) |bus| bus.publish(self.int_depth_signal, 0);
    }

    /// CPU registers back to their reset state, memory and devices untouched:
    /// the RESET instruction (not in SPRU430, behaviour assumed). The caller
    /// moves PC to `entry`.
    fn resetCore(self: *Cpu) void {
        self.acc = 0;
        self.p = 0;
        self.xt = 0;
        self.xar = @splat(0);
        self.rpc = 0;
        self.sp = 0x400;
        self.dp = 0;
        self.st0 = .{};
        self.st1 = .{};
        self.ier = 0;
        self.ifr = 0;
        self.dbgier = 0;
        self.rh = @splat(0);
        self.rl = @splat(0);
        self.stf = .{};
        self.rh_shadow = @splat(0);
        self.stf_shadow = .{};
        self.vcrc = 0;
        self.vcrcpoly = 0;
        self.vcrcsize = 0;
        self.crcmsgflip = false;
        self.rptc = null;
        self.rptb = null;
        self.rb = 0;
        self.idle_waiting = false;
        if (self.int_depth != 0) {
            self.int_depth = 0;
            if (self.trace) |bus| bus.publish(self.int_depth_signal, 0);
        }
        self.interruptStateChanged();
    }

    /// Registers `cpu.int_vector` and `cpu.int_depth` on `bus` and publishes
    /// interrupt entries and returns there.
    pub fn connect(self: *Cpu, gpa: std.mem.Allocator, bus: *trace.Bus) !void {
        self.int_vector_signal = try bus.register(gpa, .{ .scope = "cpu", .name = "int_vector", .width = 5 });
        self.int_depth_signal = try bus.register(gpa, .{ .scope = "cpu", .name = "int_depth", .width = 8 });
        self.trace = bus;
    }

    /// Runs the handlers of `table` instead of the functions it hooks. The
    /// table must be complete: hooks added later are ignored at addresses
    /// already executed.
    pub fn attachHooks(self: *Cpu, table: *hooks_mod.Table) void {
        self.hooks = table;
        // Entries record whether their PC is hooked.
        self.decode_cache = @splat(.{});
        self.flushBlocks();
    }

    /// Stops at the addresses of `set` (null: none) before executing them. The
    /// set is consulted when code is decoded: after a change of the set, the
    /// pages of the addresses added or removed must be passed to
    /// `Memory.invalidateCode`.
    pub fn setBreakpoints(self: *Cpu, set: ?*const points.Breakpoints) void {
        self.breakpoints = set;
        self.decode_cache = @splat(.{});
        self.flushBlocks();
    }

    /// Records taken branches, calls, returns and interrupt entries in `ring`
    /// (null: stops recording). Blocks built before are dropped: the recording
    /// ones are chosen when a block is built, so that a run without history
    /// pays nothing for it.
    pub fn enableHistory(self: *Cpu, ring: ?*history_mod.History) void {
        self.history = ring;
        self.decode_cache = @splat(.{});
        self.flushBlocks();
    }

    /// Runs the compiler run-time support routines natively, or interprets
    /// them (`rts_helpers.zig`).
    pub fn setNativeRoutines(self: *Cpu, enabled: bool) void {
        self.native_routines = enabled;
        self.decode_cache = @splat(.{});
        self.flushBlocks();
    }

    /// Stops before executing a zero word, or stops doing so.
    pub fn stopOnNullExec(self: *Cpu, enabled: bool) void {
        self.null_exec = enabled;
        self.decode_cache = @splat(.{});
        self.flushBlocks();
    }

    /// Lets watch hits name the instruction that caused them
    /// (`Memory.watch_pc`). The CPU must not move afterwards.
    pub fn trackWriter(self: *Cpu) void {
        self.mem.executing_pc = &self.pc;
    }

    /// `step`, executing the instruction at PC even if a breakpoint is set
    /// there: how execution resumes from a breakpoint.
    pub fn stepBypassing(self: *Cpu) Error!Event {
        const set = self.breakpoints orelse return self.step();
        const pc = self.pc;
        if (!set.contains(pc)) return self.step();
        self.bypass_pc = pc;
        self.mem.invalidateCode(pc);
        defer {
            self.bypass_pc = null;
            self.mem.invalidateCode(pc);
        }
        return self.step();
    }

    // Register halves.

    pub fn al(self: *const Cpu) u16 {
        return @truncate(self.acc);
    }

    pub fn ah(self: *const Cpu) u16 {
        return @truncate(self.acc >> 16);
    }

    pub fn setAl(self: *Cpu, v: u16) void {
        self.acc = (self.acc & 0xFFFF_0000) | v;
    }

    pub fn setAh(self: *Cpu, v: u16) void {
        self.acc = (self.acc & 0x0000_FFFF) | @as(u32, v) << 16;
    }

    pub fn t(self: *const Cpu) u16 {
        return @truncate(self.xt >> 16);
    }

    /// AL (`ax` = 0) or AH (`ax` = 1).
    fn getAx(self: *const Cpu, ax: u3) u16 {
        return if (ax == 0) self.al() else self.ah();
    }

    fn setAx(self: *Cpu, ax: u3, v: u16) void {
        if (ax == 0) self.setAl(v) else self.setAh(v);
    }

    fn ar(self: *const Cpu, n: u3) u16 {
        return @truncate(self.xar[n]);
    }

    fn setAr(self: *Cpu, n: u3, v: u16) void {
        self.xar[n] = (self.xar[n] & 0xFFFF_0000) | v;
    }

    // Flags.

    pub fn setNz16(self: *Cpu, v: u16) void {
        var st0 = self.st0;
        st0.n = v & 0x8000 != 0;
        st0.z = v == 0;
        self.st0 = st0;
    }

    pub fn setNz32(self: *Cpu, v: u32) void {
        var st0 = self.st0;
        st0.n = v & 0x8000_0000 != 0;
        st0.z = v == 0;
        self.st0 = st0;
    }

    /// Evaluates a branch/move condition code. Testing V (NOV, OV) clears it.
    inline fn condition(self: *Cpu, cond: u4) bool {
        const s = self.st0;
        return switch (cond) {
            0x0 => !s.z, // NEQ
            0x1 => s.z, // EQ
            0x2 => !s.z and !s.n, // GT
            0x3 => !s.n, // GEQ
            0x4 => s.n, // LT
            0x5 => s.z or s.n, // LEQ
            0x6 => s.c and !s.z, // HI
            0x7 => s.c, // HIS
            0x8 => !s.c, // LO
            0x9 => !s.c or s.z, // LOS
            0xA, 0xB => blk: {
                const v = s.v;
                self.st0.v = false;
                break :blk if (cond == 0xA) !v else v; // NOV, OV
            },
            0xC => !s.tc, // NTC
            0xD => s.tc, // TC
            // NBIO: the BIO input pin is not emulated and reads high.
            0xE => false,
            0xF => true, // UNC
        };
    }

    /// 32-bit add/subtract on ACC-like values: sets N, Z, C, V, and handles the
    /// overflow counter or saturation depending on OVM. `carry_in` is added by
    /// additions and subtracted (as a borrow) by subtractions.
    pub inline fn addSub32(self: *Cpu, a: u32, b: u32, carry_in: u1, subtract: bool) u32 {
        const wide: i64 = if (subtract)
            @as(i64, @as(i32, @bitCast(a))) - @as(i32, @bitCast(b)) - carry_in
        else
            @as(i64, @as(i32, @bitCast(a))) + @as(i32, @bitCast(b)) + carry_in;
        var result: u32 = if (subtract) a -% b -% carry_in else a +% b +% carry_in;
        // Flags updated in a local copy: one store to ST0 instead of one
        // read-modify-write per flag.
        var st0 = self.st0;
        st0.c = if (subtract) a >= @as(u64, b) + carry_in else @as(u64, a) + b + carry_in > 0xFFFF_FFFF;

        const positive_overflow = wide > std.math.maxInt(i32);
        const negative_overflow = wide < std.math.minInt(i32);
        if (positive_overflow or negative_overflow) {
            st0.v = true;
            if (st0.ovm) {
                result = if (positive_overflow) 0x7FFF_FFFF else 0x8000_0000;
            } else {
                st0.ovc +%= if (positive_overflow) 1 else -1;
            }
        }
        st0.n = result & 0x8000_0000 != 0;
        st0.z = result == 0;
        self.st0 = st0;
        return result;
    }

    /// Unsigned 32-bit add/subtract (ADDUL, SUBUL): N, Z, C, V as for signed
    /// operations, but the overflow counter counts carries (incremented) and
    /// borrows (decremented) instead of signed overflows, and OVM has no effect.
    pub fn addSubUnsigned32(self: *Cpu, a: u32, b: u32, subtract: bool) u32 {
        const wide: i64 = if (subtract)
            @as(i64, @as(i32, @bitCast(a))) - @as(i32, @bitCast(b))
        else
            @as(i64, @as(i32, @bitCast(a))) + @as(i32, @bitCast(b));
        const result: u32 = if (subtract) a -% b else a +% b;
        var st0 = self.st0;
        st0.c = if (subtract) a >= b else @as(u64, a) + b > 0xFFFF_FFFF;
        if (wide > std.math.maxInt(i32) or wide < std.math.minInt(i32)) st0.v = true;
        if (subtract and !st0.c) st0.ovc -%= 1;
        if (!subtract and st0.c) st0.ovc +%= 1;
        st0.n = result & 0x8000_0000 != 0;
        st0.z = result == 0;
        self.st0 = st0;
        return result;
    }

    /// Two's complement of a 32-bit value (NEG, ABS, NEGTC): 0x8000_0000 sets V
    /// and saturates to 0x7FFF_FFFF when OVM is set.
    fn negate32(self: *Cpu, v: u32) u32 {
        if (v == 0x8000_0000) {
            self.st0.v = true;
            return if (self.st0.ovm) 0x7FFF_FFFF else v;
        }
        return 0 -% v;
    }

    /// ACC:P as one 64-bit value, ACC being the high half.
    fn accP(self: *const Cpu) u64 {
        return @as(u64, self.acc) << 32 | self.p;
    }

    /// Writes ACC:P and sets N (bit 63) and Z (64-bit zero).
    fn setAccP(self: *Cpu, v: u64) void {
        self.acc = @truncate(v >> 32);
        self.p = @truncate(v);
        self.st0.n = v & (1 << 63) != 0;
        self.st0.z = v == 0;
    }

    pub fn setT(self: *Cpu, v: u16) void {
        self.xt = (self.xt & 0x0000_FFFF) | @as(u32, v) << 16;
    }

    /// 16-bit add/subtract: sets N, Z, C and V (V only set, never cleared).
    pub fn addSub16(self: *Cpu, a: u16, b: u16, subtract: bool) u16 {
        const wide: i32 = if (subtract)
            @as(i32, @as(i16, @bitCast(a))) - @as(i16, @bitCast(b))
        else
            @as(i32, @as(i16, @bitCast(a))) + @as(i16, @bitCast(b));
        const result: u16 = if (subtract) a -% b else a +% b;
        var st0 = self.st0;
        st0.c = if (subtract) a >= b else @as(u32, a) + b > 0xFFFF;
        if (wide > std.math.maxInt(i16) or wide < std.math.minInt(i16)) st0.v = true;
        st0.n = result & 0x8000 != 0;
        st0.z = result == 0;
        self.st0 = st0;
        return result;
    }

    /// Compare flags: N from the infinite-precision signed difference, Z on
    /// equality, C cleared on unsigned borrow.
    pub inline fn compare(self: *Cpu, a: i64, b: i64, a_unsigned: u32, b_unsigned: u32) void {
        var st0 = self.st0;
        st0.n = a - b < 0;
        st0.z = a == b;
        st0.c = a_unsigned >= b_unsigned;
        self.st0 = st0;
    }

    /// Sign- or zero-extends a 16-bit value depending on SXM.
    fn extend16(self: *const Cpu, v: u16) u32 {
        return if (self.st0.sxm) @bitCast(@as(i32, @as(i16, @bitCast(v)))) else v;
    }

    /// Lower bits of a 64-bit product selected by the product shift mode, as
    /// stored into P by IMPYL/IMPYXUL: PM = 0 shifts left by 1, PM = 1 keeps
    /// bits 31:0, PM = 2..7 keep bits (31 + PM - 1):(PM - 1).
    fn productBits(self: *const Cpu, product: i64) u32 {
        const pm = self.st0.pm;
        if (pm == 0) return @truncate(@as(u64, @bitCast(product)) << 1);
        return @truncate(@as(u64, @bitCast(product >> @intCast(pm - 1))));
    }

    /// P shifted by the product shift mode: PM = 0 shifts left by 1, PM = 1 is
    /// unshifted, PM = 2..7 shift right arithmetically by 1..6 (PM = 5 is -4 in
    /// C28x addressing mode).
    fn productShifted(self: *const Cpu) u32 {
        return self.pmShifted(self.p);
    }

    /// `v` shifted by the product shift mode, as P in `productShifted`.
    fn pmShifted(self: *const Cpu, v: u32) u32 {
        const pm = self.st0.pm;
        if (pm == 0) return v << 1;
        const signed: i32 = @bitCast(v);
        return @bitCast(signed >> @intCast(pm - 1));
    }

    /// Address in the high 64K of program space (0x3F0000 + `low`) of the
    /// C2xLP-compatible `*(pma)` and `*AL` operands and branch targets.
    fn highProgram(low: u32) Address {
        return 0x3F_0000 | @as(Address, @as(u16, @truncate(low)));
    }

    /// Post-increment of a `*XAR7++` program-memory operand (`i.reg` = 1) by
    /// `words`: skipped when the `loc` operand itself moves XAR7 (`*XAR7++`,
    /// `*--XAR7`), which has priority.
    fn stepXar7(self: *Cpu, i: *const Instruction, words: u32) void {
        if (i.reg == 1 and i.loc != 0x87 and i.loc != 0x8F) self.xar[7] +%= words;
    }

    /// Illegal-instruction trap: as TRAP #19, the return address being the word
    /// after the offending one. Stops execution when vector 19 is not set up
    /// (no boot ROM handler is emulated).
    fn illegalInstruction(self: *Cpu, next: Address) Error!Outcome {
        const pc = self.enterInterrupt(illegal_vector, next, false) catch |err| return switch (err) {
            error.InterruptVectorUnavailable, error.InvalidInterruptVector => error.IllegalInstruction,
            else => err,
        };
        if (self.mem.catch_exceptions.contains(.illegal_instruction)) self.catchIllegalInstruction();
        return .{ .pc = pc, .cycles = software_interrupt_cycles };
    }

    /// The debugger catches the illegal-instruction trap: the CPU stops at
    /// the end of this instruction (`finishSlow`), in the handler.
    noinline fn catchIllegalInstruction(self: *Cpu) void {
        @branchHint(.cold);
        self.mem.caught = .illegal_instruction;
        self.mem.debug_halt = .exception;
        self.mem.exit_at = 0;
        self.mem.device_activity = true;
        self.attention = true;
    }

    /// Data operand of the C2xLP data moves (`DMOV`, `MOVAD`, `MOVDL`, `XMACD`):
    /// a register addressing mode is an illegal instruction (null).
    inline fn dataMoveOperand(self: *Cpu, comptime class: LocClass, loc: u8, comptime width: Width) Error!?Address {
        return switch (try self.resolveAs(class, loc, width)) {
            .mem => |addr| addr,
            else => null,
        };
    }

    // Addressing modes.

    /// Resolves a loc16/loc32 addressing-mode byte, applying its pointer
    /// pre/post-modification. Only the C28x modes of AMODE = 0 are supported.
    inline fn resolve(self: *Cpu, loc: u8, comptime width: Width) Error!Operand {
        if (self.st1.amode) return error.UnsupportedAddressingMode;
        const increment: u32 = if (width == .w32) 2 else 1;
        const n: u3 = @truncate(loc);
        return switch (loc >> 6) {
            // @6bit: direct, relative to DP.
            0b00 => blk: {
                if (self.st1.page0) return error.UnsupportedAddressingMode;
                break :blk .{ .mem = @truncate(@as(u32, self.dp) << 6 | (loc & 0x3F)) };
            },
            // *-SP[6bit]
            0b01 => .{ .mem = self.sp -% (loc & 0x3F) },
            // *+XARn[3bit]
            0b11 => .{ .mem = @truncate(self.xar[n] +% ((loc >> 3) & 7)) },
            0b10 => switch ((loc >> 3) & 7) {
                0b000 => blk: { // *XARn++
                    const addr: Address = @truncate(self.xar[n]);
                    self.xar[n] +%= increment;
                    break :blk .{ .mem = addr };
                },
                0b001 => blk: { // *--XARn
                    self.xar[n] -%= increment;
                    break :blk .{ .mem = @truncate(self.xar[n]) };
                },
                0b010 => .{ .mem = @truncate(self.xar[n] +% self.ar(0)) }, // *+XARn[AR0]
                0b011 => .{ .mem = @truncate(self.xar[n] +% self.ar(1)) }, // *+XARn[AR1]
                0b100 => switch (width) { // @ARn / @XARn
                    .w16 => .{ .reg16 = @fromBackingInt(@intCast(n)) },
                    .w32 => .{ .reg32 = @fromBackingInt(@intCast(n)) },
                },
                0b101 => switch (width) {
                    .w16 => .{ .reg16 = switch (n) {
                        0 => .ah,
                        1 => .al,
                        2 => .ph,
                        3 => .pl,
                        4 => .th,
                        5 => .sp,
                        else => return error.UnsupportedAddressingMode,
                    } },
                    .w32 => .{ .reg32 = switch (n) {
                        1 => .acc,
                        3 => .p,
                        4 => .xt,
                        else => return error.UnsupportedAddressingMode,
                    } },
                },
                0b111 => switch (n) {
                    0b101 => blk: { // *SP++
                        const addr = self.sp;
                        self.sp +%= @intCast(increment);
                        break :blk .{ .mem = addr };
                    },
                    0b110 => blk: { // *--SP
                        self.sp -%= @intCast(increment);
                        break :blk .{ .mem = self.sp };
                    },
                    else => error.UnsupportedAddressingMode,
                },
                else => error.UnsupportedAddressingMode,
            },
            else => unreachable,
        };
    }

    inline fn read16(self: *Cpu, op: Operand) Error!u16 {
        return switch (op) {
            .mem => |addr| self.mem.read16(addr),
            .reg16 => |r| switch (r) {
                .ah => self.ah(),
                .al => self.al(),
                .ph => @truncate(self.p >> 16),
                .pl => @truncate(self.p),
                .th => self.t(),
                .sp => self.sp,
                else => self.ar(@intCast(@backingInt(r))),
            },
            .reg32 => unreachable,
        };
    }

    inline fn write16(self: *Cpu, op: Operand, v: u16) Error!void {
        switch (op) {
            .mem => |addr| try self.mem.write16(addr, v),
            .reg16 => |r| switch (r) {
                .ah => self.setAh(v),
                .al => self.setAl(v),
                .ph => self.p = (self.p & 0x0000_FFFF) | @as(u32, v) << 16,
                .pl => self.p = (self.p & 0xFFFF_0000) | v,
                .th => self.xt = (self.xt & 0x0000_FFFF) | @as(u32, v) << 16,
                .sp => self.sp = v,
                else => self.setAr(@intCast(@backingInt(r)), v),
            },
            .reg32 => unreachable,
        }
    }

    inline fn read32(self: *Cpu, op: Operand) Error!u32 {
        return switch (op) {
            .mem => |addr| self.mem.read32(addr),
            .reg32 => |r| switch (r) {
                .acc => self.acc,
                .p => self.p,
                .xt => self.xt,
                else => self.xar[@backingInt(r)],
            },
            .reg16 => unreachable,
        };
    }

    inline fn write32(self: *Cpu, op: Operand, v: u32) Error!void {
        switch (op) {
            .mem => |addr| try self.mem.write32(addr, v),
            .reg32 => |r| switch (r) {
                .acc => self.acc = v,
                .p => self.p = v,
                .xt => self.xt = v,
                else => self.xar[@backingInt(r)] = v,
            },
            .reg16 => unreachable,
        }
    }

    /// `resolve` for a `loc` of class `class`.
    inline fn resolveAs(self: *Cpu, comptime class: LocClass, loc: u8, comptime width: Width) Error!Operand {
        if (class == .any) return self.resolve(loc, width);
        if (self.st1.amode) return error.UnsupportedAddressingMode;
        return switch (class) {
            .any => unreachable,
            .direct => blk: {
                if (self.st1.page0) return error.UnsupportedAddressingMode;
                break :blk .{ .mem = @truncate(@as(u32, self.dp) << 6 | (loc & 0x3F)) };
            },
            .sp_rel => .{ .mem = self.sp -% (loc & 0x3F) },
            .xar_offset => .{ .mem = @truncate(self.xar[loc & 7] +% ((loc >> 3) & 7)) },
            .xar_indexed => .{ .mem = @truncate(self.xar[loc & 7] +% self.ar(@intCast((loc >> 3) & 1))) },
            .xar_reg => switch (width) {
                .w16 => .{ .reg16 = @enumFromInt(@as(u3, @truncate(loc))) },
                .w32 => .{ .reg32 = @enumFromInt(@as(u3, @truncate(loc))) },
            },
            .acc_reg => switch (width) {
                .w16 => .{ .reg16 = .al },
                .w32 => .{ .reg32 = .acc },
            },
        };
    }

    inline fn readLoc16As(self: *Cpu, comptime class: LocClass, loc: u8) Error!u16 {
        return self.read16(try self.resolveAs(class, loc, .w16));
    }

    inline fn readLoc32As(self: *Cpu, comptime class: LocClass, loc: u8) Error!u32 {
        return self.read32(try self.resolveAs(class, loc, .w32));
    }

    /// Byte operand of the byte loads (`MOVB AX.LSB,loc16`): with
    /// `*+XARn[offset]` (3-bit, AR0 or AR1 offset), the offset counts bytes, odd
    /// offsets selecting the high byte of word XARn + offset / 2; the other
    /// modes read the low byte of the word they address.
    fn readByteLoc16(self: *Cpu, loc: u8) Error!u8 {
        const offset: ?u32 = switch (LocClass.of(loc)) {
            .xar_offset => (loc >> 3) & 7,
            .xar_indexed => self.ar(@intCast((loc >> 3) & 1)),
            else => null,
        };
        const byte_offset = offset orelse return @truncate(try self.readLoc16(loc));
        const word = try self.mem.read16(@truncate(self.xar[loc & 7] +% (byte_offset >> 1)));
        return @truncate(if (byte_offset & 1 != 0) word >> 8 else word);
    }

    /// Byte store of `MOVB loc16,AX.LSB`: same byte selection as
    /// `readByteLoc16`, the other byte of the word is kept.
    fn writeByteLoc16(self: *Cpu, loc: u8, value: u8) Error!void {
        const offset: ?u32 = switch (LocClass.of(loc)) {
            .xar_offset => (loc >> 3) & 7,
            .xar_indexed => self.ar(@intCast((loc >> 3) & 1)),
            else => null,
        };
        if (offset) |byte_offset| {
            const address: Address = @truncate(self.xar[loc & 7] +% (byte_offset >> 1));
            const word = try self.mem.read16(address);
            const merged = if (byte_offset & 1 != 0) (word & 0x00FF) | @as(u16, value) << 8 else (word & 0xFF00) | value;
            return self.mem.write16(address, merged);
        }
        const op = try self.resolve(loc, .w16);
        const merged = (try self.read16(op) & 0xFF00) | value;
        try self.store16(op, merged);
    }

    inline fn readLoc16(self: *Cpu, loc: u8) Error!u16 {
        return self.read16(try self.resolve(loc, .w16));
    }

    inline fn readLoc32(self: *Cpu, loc: u8) Error!u32 {
        return self.read32(try self.resolve(loc, .w32));
    }

    /// Plain 16-bit store: sets N and Z only when the destination is AH or AL.
    inline fn store16(self: *Cpu, op: Operand, v: u16) Error!void {
        try self.write16(op, v);
        if (op.isAx()) self.setNz16(v);
    }

    /// Plain 32-bit store: sets N and Z only when the destination is ACC.
    inline fn store32(self: *Cpu, op: Operand, v: u32) Error!void {
        try self.write32(op, v);
        if (op.isAcc()) self.setNz32(v);
    }

    inline fn push16(self: *Cpu, v: u16) Error!void {
        try self.mem.write16(self.sp, v);
        self.sp +%= 1;
    }

    inline fn pop16(self: *Cpu) Error!u16 {
        self.sp -%= 1;
        return self.mem.read16(self.sp);
    }

    /// 32-bit push: the low word goes to the even address of the pair at SP.
    fn push32(self: *Cpu, v: u32) Error!void {
        try self.mem.write32(self.sp, v);
        self.sp +%= 2;
    }

    fn pop32(self: *Cpu) Error!u32 {
        self.sp -%= 2;
        return self.mem.read32(self.sp);
    }

    // Execution.

    /// Fetches, decodes and executes one instruction. An instruction following
    /// RPT runs all its repetitions in a single step.
    pub fn step(self: *Cpu) Error!Event {
        // A reset requested from outside the devices since the last step is
        // applied at the end of this one.
        self.attention = true;
        self.cycle_limit = std.math.maxInt(u64);
        return if (self.history != null) self.stepInline(true) else self.stepInline(false);
    }

    /// `record`: taken control transfers go to the history.
    inline fn stepInline(self: *Cpu, comptime record: bool) Error!Event {
        const pc = self.pc;
        const entry = &self.decode_cache[cacheIndex(pc, decode_cache_len)];
        if (entry.pc != pc or entry.gen != self.page_gens[pc / memory.page_words]) try self.decode(entry, pc);
        self.instructions += 1;
        const instr = &entry.instr;

        if (self.rptc != null) return self.stepRepeated(instr);
        const outcome = try self.execute(instr);
        if (record) self.recordTransfer(pc, instr, outcome.pc);
        return self.finish(outcome, 0);
    }

    /// Pushes the transfer `instr` at `pc` made to `target` to the history,
    /// when it is a taken one.
    noinline fn recordTransfer(self: *Cpu, pc: Address, instr: *const Instruction, target: Address) void {
        if (target == pc +% instr.size) return;
        const kind: history_mod.Kind = switch (instr.op) {
            inline else => |opcode| historyKind(opcode) orelse return,
        };
        self.history.?.push(.{ .cycle = self.cycles, .source = pc, .target = target, .kind = kind });
    }

    /// Executes `instr` after RPT: all repetitions in this step.
    fn stepRepeated(self: *Cpu, instr: *const Instruction) Error!Event {
        return self.finish(try self.executeRepeated(null, .any, instr), 0);
    }

    /// Runs `instr` after RPT: all repetitions, the cycles of which are in the
    /// outcome. `opcode` is the operation of `instr` when known at compile time.
    inline fn executeRepeated(self: *Cpu, comptime opcode: ?Op, comptime class: LocClass, instr: *const Instruction) Error!Outcome {
        const count = self.rptc.?;
        self.rptc = null;
        var extra_cycles: u64 = 0;
        if (if (opcode) |o| comptime o.repeatable() else instr.op.repeatable()) {
            // N+1 executions: the first costs the instruction's cycle count,
            // each repetition one more cycle.
            if (count == 0 or !try self.repeatKernel(instr, count)) {
                for (0..count) |k| {
                    self.rpt_index = @intCast(k);
                    _ = try self.executeAs(opcode, class, instr);
                }
            }
            self.rpt_index = count;
            extra_cycles = count;
            self.instructions += count;
        } else if (opcode == null and instr.op == .breakpoint) {
            // Stopped between RPT and the instruction it repeats: the repeat
            // applies once execution resumes.
            self.rptc = count;
        }
        var outcome = try self.executeAs(opcode, class, instr);
        self.rpt_index = 0;
        outcome.cycles += @intCast(extra_cycles);
        return outcome;
    }

    /// `execute`, specialised when the operation is known at compile time.
    inline fn executeAs(self: *Cpu, comptime opcode: ?Op, comptime class: LocClass, i: *const Instruction) Error!Outcome {
        const o = opcode orelse return self.execute(i);
        return if (comptime isHot(o)) self.executeHotOp(o, class, i) else self.executeRestOp(o, class, i);
    }

    /// Decode cache miss: fills `entry` with the instruction at `pc`.
    fn decode(self: *Cpu, entry: *DecodedEntry, pc: Address) Error!void {
        @branchHint(.unlikely);
        const instr = try self.decodeAt(pc);
        // Not cached when it lives outside plain memory, or spans two pages
        // (only the generation of the first is tracked).
        const spans_pages = instr.size == 2 and (pc +% 1) % memory.page_words == 0;
        const gen = self.mem.codeGeneration(pc);
        entry.* = .{
            .pc = if (gen == null or spans_pages) DecodedEntry.invalid_pc else pc,
            .gen = gen orelse 0,
            .instr = instr,
        };
    }

    /// The instruction at `pc`, through the decode cache: blocks are rebuilt
    /// far more often than their code changes (block cache conflicts).
    fn cachedInstructionAt(self: *Cpu, pc: Address) Error!Instruction {
        const entry = &self.decode_cache[cacheIndex(pc, decode_cache_len)];
        if (entry.pc != pc or entry.gen != self.page_gens[pc / memory.page_words]) try self.decode(entry, pc);
        return entry.instr;
    }

    /// The instruction at `pc`: a `.breakpoint` one at a debugger breakpoint, a
    /// `.hook` one at a hooked address, an illegal
    /// instruction trap (ITRAP0 of the same size) for an extension the device
    /// lacks, a one-word ITRAP0 for an invalid encoding (as the device traps
    /// invalid opcodes, the return address being the next word).
    fn decodeAt(self: *Cpu, pc: Address) Error!Instruction {
        const words = try self.mem.fetch(pc);
        if (self.breakpoints) |set| if (pc != self.bypass_pc and set.contains(pc)) return .{ .op = .breakpoint };
        if (self.null_exec and words & 0xFFFF == 0 and pc != self.bypass_pc) return .{ .op = .breakpoint };
        const hook = if (self.hooks) |table| table.find(pc) else null;
        if (hook) |index| return .{ .op = .hook, .imm = index };
        // Not with the history on: the routine's branches and return would be missing from it.
        if (self.native_routines and self.history == null) if (self.nativeRoutineAt(pc)) |slot| return .{ .op = .native_call, .imm = slot };
        if (self.ti_otp_region) |otp| if (otp.contains(pc)) return error.TiOtpRoutineNotModelled;
        const instr = decode_mod.decode(@truncate(words), @truncate(words >> 16)) orelse return .{ .op = .itrap0 };
        if (instr.op.extension()) |ext| {
            if (!self.extensions.contains(ext)) return .{ .op = .itrap0, .size = instr.size };
        }
        return instr;
    }

    /// Slot in `rts_matches` of the run-time support routine starting at `pc`,
    /// null when there is none or a breakpoint lies in its code.
    fn nativeRoutineAt(self: *Cpu, pc: Address) ?u8 {
        // Blocks are rebuilt more often than the code changes: same match.
        for (&self.rts_matches.slots, 0..) |*slot, k| {
            if (slot.pc == pc and slot.current(self.page_gens)) return @intCast(k);
        }
        const found = rts.match(self.mem, pc) orelse return null;
        if (self.breakpoints) |set| for (rts.spans(&found, self.mem)) |span| {
            for (span.start..span.start + span.len) |addr| if (set.contains(@intCast(addr))) return null;
        };
        return self.rts_matches.add(found);
    }

    /// Whether resolving the loc16/loc32 addressing-mode byte leaves the
    /// registers untouched, so a repeated instruction sees the same operand
    /// at each repetition.
    fn locIsStable(loc: u8) bool {
        if (loc >> 6 != 0b10) return true;
        return switch ((loc >> 3) & 7) {
            0b000, 0b001 => false,
            0b111 => (loc & 7) != 5 and (loc & 7) != 6,
            else => true,
        };
    }

    /// Native kernel for the first `count` (> 0) repetitions of an RPT-repeated
    /// instruction: leaves the state the per-step loop would, and returns true.
    /// Returns false, with no effect, when the per-step loop must run them:
    /// unsupported instruction or operand, device or unmapped memory involved.
    fn repeatKernel(self: *Cpu, instr: *const Instruction, count: u16) Error!bool {
        if (!self.rpt_kernels) return false;
        switch (instr.op) {
            .subcul_acc_loc32 => {
                if (!locIsStable(instr.loc)) return false;
                const op = try self.resolve(instr.loc, .w32);
                // ACC and P change at each repetition.
                if (op == .reg32 and (op.reg32 == .acc or op.reg32 == .p)) return false;
                if (op == .mem and self.mem.deviceAt(op.mem) != null) return false;
                self.subculSteps(try self.read32(op), count);
            },
            .subcu_acc_loc16 => {
                if (!locIsStable(instr.loc)) return false;
                const op = try self.resolve(instr.loc, .w16);
                if (op == .reg16 and (op.reg16 == .ah or op.reg16 == .al)) return false;
                if (op == .mem and self.mem.deviceAt(op.mem) != null) return false;
                self.subcuSteps(try self.read16(op), count);
            },
            .pread, .pwrite => {
                // Only the block copy form: the data side is `*XARn++`.
                if (instr.loc & 0xF8 != 0x80 or self.st1.amode) return false;
                const n: u3 = @truncate(instr.loc);
                if (n == 7) return false;
                const data_addr: Address = @truncate(self.xar[n]);
                const prog_addr: Address = @truncate(self.xar[7]);
                const from_addr = if (instr.op == .pread) prog_addr else data_addr;
                const to_addr = if (instr.op == .pread) data_addr else prog_addr;
                if (@as(u32, from_addr) < @as(u32, to_addr) + count and @as(u32, to_addr) < @as(u32, from_addr) + count) return false;
                const from = self.mem.plainWords(from_addr, count, .read) orelse return false;
                const to = self.mem.plainWords(to_addr, count, .write) orelse return false;
                @memcpy(to, from);
                self.xar[n] +%= count;
            },
            // Block copy between `*(0:16bit)` and `*XARn++`.
            .mov_abs16_loc16, .mov_loc16_abs16 => {
                if (instr.loc & 0xF8 != 0x80 or self.st1.amode) return false;
                const n: u3 = @truncate(instr.loc);
                const data_addr: Address = @truncate(self.xar[n]);
                const abs_addr: Address = @as(u16, @truncate(instr.imm));
                // The 16-bit address wraps within the low 64K.
                if (@as(u32, abs_addr) + count > 0x1_0000) return false;
                const from_addr = if (instr.op == .mov_loc16_abs16) abs_addr else data_addr;
                const to_addr = if (instr.op == .mov_loc16_abs16) data_addr else abs_addr;
                if (@as(u32, from_addr) < @as(u32, to_addr) + count and @as(u32, to_addr) < @as(u32, from_addr) + count) return false;
                const from = self.mem.plainWords(from_addr, count, .read) orelse return false;
                const to = self.mem.plainWords(to_addr, count, .write) orelse return false;
                @memcpy(to, from);
                self.xar[n] +%= count;
            },
            // Block fill through `*XARn++`.
            .mov_loc16_imm16, .mov_loc16_zero, .mov_loc16_ax => {
                if (instr.loc & 0xF8 != 0x80 or self.st1.amode) return false;
                const n: u3 = @truncate(instr.loc);
                const to = self.mem.plainWords(@truncate(self.xar[n]), count, .write) orelse return false;
                @memset(to, switch (instr.op) {
                    .mov_loc16_imm16 => @as(u16, @truncate(instr.imm)),
                    .mov_loc16_zero => 0,
                    else => self.getAx(instr.reg),
                });
                self.xar[n] +%= count;
            },
            else => return false,
        }
        return true;
    }

    /// One SUBCUL step with divisor `den`: flags other than C left to the caller.
    inline fn subculStep(self: *Cpu, den: u32) void {
        // ACC:P holds remainder:quotient, shifted left by one per step.
        const shifted = @as(u64, self.acc) << 1 | self.p >> 31;
        if (shifted >= den) {
            self.acc = @truncate(shifted - den);
            self.p = self.p << 1 | 1;
            self.st0.c = true;
        } else {
            self.acc = @truncate(shifted);
            self.p <<= 1;
            self.st0.c = false;
        }
    }

    /// `steps` (> 0) SUBCUL steps. With ACC < `den`, the remainder stays below
    /// `den` and each chunk of up to 32 steps is one 64-bit by 32-bit division.
    pub fn subculSteps(self: *Cpu, den: u32, steps: u32) void {
        if (den == 0 or self.acc >= den) {
            for (0..steps) |_| self.subculStep(den);
        } else {
            var left = steps;
            while (left > 0) {
                const n: u6 = @intCast(@min(left, 32));
                const dividend = @as(u64, self.acc) << n | @as(u64, self.p) >> (32 - n);
                const quotient = dividend / den;
                self.acc = @intCast(dividend % den);
                self.p = @truncate(@as(u64, self.p) << n | quotient);
                self.st0.c = quotient & 1 != 0;
                left -= n;
            }
        }
        self.setNz32(self.acc);
    }

    /// One SUBCU step with divisor `den`: flags other than C left to the caller.
    inline fn subcuStep(self: *Cpu, den: u16) void {
        // The reference writes the condition as "temp > 0"; the subtraction is
        // kept when it does not borrow (temp >= 0), which is what the documented
        // C flag and the division algorithm require.
        const shifted = @as(u64, self.acc) << 1;
        const scaled = @as(u64, den) << 16;
        if (shifted >= scaled) {
            self.acc = @as(u32, @truncate(shifted - scaled)) +% 1;
            self.st0.c = true;
        } else {
            self.acc = @truncate(shifted);
            self.st0.c = false;
        }
    }

    /// `steps` (> 0) SUBCU steps, as `subculSteps` with ACC = remainder:dividend
    /// halves and chunks of up to 16 steps.
    pub fn subcuSteps(self: *Cpu, den: u16, steps: u32) void {
        if (den == 0 or self.acc >> 16 >= den) {
            for (0..steps) |_| self.subcuStep(den);
        } else {
            var left = steps;
            while (left > 0) {
                const n: u5 = @intCast(@min(left, 16));
                const low: u32 = self.acc & 0xFFFF;
                const dividend = (self.acc >> 16) << n | low >> (16 - n);
                const quotient = dividend / den;
                self.acc = (dividend % den) << 16 | ((low << n) & 0xFFFF) | quotient;
                self.st0.c = quotient & 1 != 0;
                left -= n;
            }
        }
        self.setNz32(self.acc);
    }

    /// Ends an instruction: PC moved to `outcome.pc`, cycles spent. The repeat
    /// block and pending device resets are only looked at when `attention`
    /// is set or a device ran.
    inline fn finish(self: *Cpu, outcome: Outcome, extra_cycles: u64) Error!Event {
        const spent = outcome.cycles + extra_cycles;
        self.pc = outcome.pc;
        self.cycles += spent;
        self.mem.advance(spent);
        if (self.attention or self.mem.device_activity) {
            if (try self.finishSlow()) return .debug_halt;
        }
        return eventOf(outcome.event);
    }

    /// Applies the repeat block (PC moved through its loop), interrupt requests
    /// from the PIE, a pending device reset, then takes the highest-priority
    /// maskable interrupt pending and enabled. True when the CPU must stop for
    /// the debugger (`Memory.debug_halt`): resets and interrupts then wait for
    /// execution to resume.
    fn finishSlow(self: *Cpu) Error!bool {
        @branchHint(.unlikely);
        if (self.mem.debug_halt != .none) return self.finishHalted();
        if (!self.mem.run_stop) return self.finishDevices();
        // A device asked the run to return to its host: after what the
        // instruction left to do (repeat block, interrupt entry).
        if (try self.finishDevices()) return true;
        self.mem.debug_halt = .run_stop;
        self.attention = true;
        return true;
    }

    /// `finishSlow` without a stop pending.
    fn finishDevices(self: *Cpu) Error!bool {
        @branchHint(.unlikely);
        self.loopRepeatBlock();
        _ = self.mem.takeDeviceActivity();
        if (self.pie) |pie| self.ifr |= pie.takeRequests();
        self.attention = self.rptb != null;
        if (self.reset_controller) |ctl| if (ctl.request) |cause| return self.applyReset(ctl, cause);
        if (self.pie) |pie| if (pie.nmi_request) {
            // Not between RPT and the instruction it repeats either.
            if (self.rptc != null) {
                self.attention = true;
                return false;
            }
            _ = pie.takeNmi();
            return self.takeNmi();
        };
        if (self.st1.intm or self.ifr & self.ier == 0) return false;
        // Not between RPT and the instruction it repeats: taken after it.
        if (self.rptc != null) {
            self.attention = true;
            return false;
        }
        try self.takeInterrupt();
        return false;
    }

    /// Moves PC back to the start of the armed repeat block at its end, or
    /// leaves the block after its last pass.
    inline fn loopRepeatBlock(self: *Cpu) void {
        const block = if (self.rptb) |*block| block else return;
        if (self.pc != block.end) return;
        if (block.count == 0) {
            self.rptb = null;
        } else {
            block.count -= 1;
            self.pc = block.start;
        }
    }

    /// `finishSlow` with a debugger stop pending. On a breakpoint, the
    /// instruction there has not run: nothing to finish. After a watched
    /// access, the repeat block goes on as after any instruction. Device
    /// activity, resets and interrupts are left for when execution resumes
    /// (`run` and `step` start with `attention` set).
    fn finishHalted(self: *Cpu) bool {
        @branchHint(.cold);
        if (self.mem.debug_halt == .watchpoint) self.loopRepeatBlock();
        self.attention = true;
        return true;
    }

    /// Device reset requested by `ctl`, unless the debugger catches it
    /// (true: the CPU stops, the reset is held until it resumes).
    fn applyReset(self: *Cpu, ctl: *reset_mod.Controller, cause: reset_mod.Cause) bool {
        @branchHint(.cold);
        if ((cause == .wdrs or cause == .nmiwdrs) and self.mem.catch_exceptions.contains(.watchdog_reset)) {
            ctl.request = null;
            self.held_reset = cause;
            return self.haltOnException(.watchdog_reset);
        }
        self.reset(cause);
        return false;
    }

    /// `finishSlow` stopping on a caught exception.
    fn haltOnException(self: *Cpu, exception: points.Exception) bool {
        @branchHint(.cold);
        self.mem.caught = exception;
        self.mem.debug_halt = .exception;
        return self.finishHalted();
    }

    /// Applies the watchdog reset held by a caught `.watchdog_reset`, if any:
    /// called by the debugger before execution resumes.
    pub fn releaseHeldReset(self: *Cpu) void {
        const cause = self.held_reset orelse return;
        self.held_reset = null;
        self.reset(cause);
    }

    /// Hardware entry of the highest-priority interrupt pending and enabled:
    /// IFR bit cleared, then as INTR, the PC being the return address.
    fn takeInterrupt(self: *Cpu) Error!void {
        const pending = self.ifr & self.ier;
        const bit: u4 = if (pending & rtosint_bit != 0) 15 else @intCast(@ctz(pending));
        self.ifr &= ~(@as(u16, 1) << bit);
        // Woken from IDLE: returns after it.
        const return_pc = if (self.idle_waiting) self.pc +% 1 else self.pc;
        self.idle_waiting = false;
        self.pc = try self.enterInterrupt(@as(u5, bit) + 1, return_pc, true);
        self.cycles += interrupt_latency;
        self.mem.advance(interrupt_latency);
    }

    /// Hardware entry of the NMI: as INTR NMI, whatever INTM, the PC being the
    /// return address. True when the debugger catches it: the CPU stops in
    /// the handler.
    fn takeNmi(self: *Cpu) Error!bool {
        @branchHint(.cold);
        const return_pc = if (self.idle_waiting) self.pc +% 1 else self.pc;
        self.idle_waiting = false;
        self.pc = try self.enterInterrupt(decode_mod.nmi_vector, return_pc, false);
        self.cycles += interrupt_latency;
        self.mem.advance(interrupt_latency);
        if (self.mem.catch_exceptions.contains(.nmi)) return self.haltOnException(.nmi);
        return false;
    }

    /// Interrupt entry common to hardware interrupts, INTR, TRAP and the
    /// illegal-instruction trap: context saved on the stack, ST1 set up for the
    /// ISR, repeat block suspended (RB.RAS = RA, RA = 0).
    /// Returns the ISR address. `clear_ier` clears the IER bit of `vector`
    /// (hardware interrupts and INTR, vectors 1 to 16).
    fn enterInterrupt(self: *Cpu, vector: u5, return_pc: Address, clear_ier: bool) Error!Address {
        const isr = try self.fetchVector(vector);
        // SP + 1 then even-aligned 32-bit stores: the first pair never
        // overwrites the word below SP, whatever the parity of SP.
        self.sp +%= 1;
        try self.push32(@as(u32, self.t()) << 16 | @as(u16, @bitCast(self.st0)));
        try self.push32(self.acc);
        try self.push32(self.p);
        try self.push32(@as(u32, self.ar(1)) << 16 | self.ar(0));
        try self.push32(@as(u32, self.dp) << 16 | @as(u16, @bitCast(self.st1)));
        // DBGSTAT (debug state, not modelled) saved as 0, above IER.
        try self.push32(self.ier);
        try self.push32(return_pc);
        if (clear_ier and vector >= 1 and vector <= 16) self.ier &= ~(@as(u16, 1) << @intCast(vector - 1));
        var st1 = self.st1;
        st1.intm = true;
        st1.dbgm = true;
        st1.loop = false;
        st1.eallow = false;
        st1.idlestat = false;
        self.st1 = st1;
        const rb = self.rbValue();
        self.rb = rb & ~(rb_ras | rb_ra) | (if (rb & rb_ra != 0) rb_ras else 0);
        self.rptb = null;
        self.int_depth +|= 1;
        if (self.trace) |bus| {
            if (vector != self.int_vector) bus.publish(self.int_vector_signal, vector);
            bus.publish(self.int_depth_signal, self.int_depth);
        }
        self.int_vector = vector;
        if (self.history) |ring| ring.push(.{ .cycle = self.cycles, .source = return_pc, .target = isr, .kind = .interrupt });
        return isr;
    }

    /// ISR address of `vector`: from the PIE vector table with VMAP = 1 (the
    /// PIE picking the channel of INT1 to INT12), from address 0 with
    /// VMAP = 0. Fails, recording `vector_fault`, for a boot ROM vector (VMAP = 1
    /// with the PIE disabled) and a null or non-executable vector.
    fn fetchVector(self: *Cpu, vector: u5) Error!Address {
        const at: Address = if (!self.st1.vmap) 2 * @as(Address, vector) else blk: {
            const pie = self.pie orelse break :blk null;
            if (!pie.enabled) break :blk null;
            break :blk if (vector >= 1 and vector <= pie_mod.group_count)
                pie.acknowledge(@intCast(vector))
            else
                pie_mod.cpuVectorAddress(vector);
        } orelse {
            self.vector_fault = .{ .vector = vector, .address = null };
            return error.InterruptVectorUnavailable;
        };
        const isr = try self.mem.read32(at) & 0x3F_FFFF;
        const region = self.mem.regionAt(@intCast(isr));
        if (isr == 0 or region == null or region.?.kind == .peripheral) {
            self.vector_fault = .{ .vector = vector, .address = at, .isr = isr };
            return error.InvalidInterruptVector;
        }
        return @intCast(isr);
    }

    /// IFR, IER or INTM changed: interrupts are looked at after the current
    /// instruction, which ends a running block.
    inline fn interruptStateChanged(self: *Cpu) void {
        self.attention = true;
        self.mem.exit_at = 0;
    }

    /// The RB register.
    pub fn rbValue(self: *const Cpu) u32 {
        const block = self.rptb orelse return self.rb;
        const size: u32 = (block.end -% block.start) & 0x7F;
        return self.rb & rb_ras | rb_ra | size << 23 | @as(u32, block.end & 0x7F) << 16 | block.count;
    }

    /// Loads RB. With RA set, the block resumes around `pc`, which must be
    /// inside it: as the hardware, only the low 7 bits of its end address
    /// (RE) are known, the end is the first address from `pc` matching them.
    fn setRb(self: *Cpu, value: u32, pc: Address) void {
        self.rb = value & ~rb_ra;
        if (value & rb_ra == 0) {
            self.rptb = null;
            return;
        }
        const re: Address = @truncate(value >> 16 & 0x7F);
        const size: Address = @truncate(value >> 23 & 0x7F);
        const end = pc +% ((re -% pc) & 0x7F);
        self.rptb = .{ .start = end -% size, .end = end, .count = @truncate(value) };
        self.attention = true;
    }

    /// IDLE: stops at the instruction until an interrupt enabled in IER is
    /// pending, whatever INTM, then resumes after it (through the ISR when INTM
    /// is clear, `takeInterrupt`). Nothing executes meanwhile: each step of the
    /// wait moves emulated time to the next device state change, within the
    /// cycle budget of `run`, and is not counted as an instruction.
    fn executeIdle(self: *Cpu, next: Address) Error!Outcome {
        @branchHint(.cold);
        if (self.lpmcr) |at| if (try self.mem.read16(at) & 0x3 != 0) return error.UnsupportedLowPowerMode;
        const waited = self.idle_waiting;
        if (waited) self.instructions -= 1;
        if (self.pie) |pie| self.ifr |= pie.takeRequests();
        const nmi = if (self.pie) |pie| pie.nmi_request else false;
        if (nmi) {
            // Taken at the end of this step (`finishSlow`), returning after IDLE.
            self.idle_waiting = true;
            self.st1.idlestat = false;
            self.interruptStateChanged();
            return .{ .pc = self.pc, .cycles = if (waited) 0 else idle_cycles };
        }
        if (self.ifr & self.ier != 0) {
            self.idle_waiting = false;
            self.st1.idlestat = false;
            self.interruptStateChanged();
            return .{ .pc = next, .cycles = if (waited) 0 else idle_cycles };
        }
        self.st1.idlestat = true;
        self.idle_waiting = true;
        if (!waited) return .{ .pc = self.pc, .cycles = idle_cycles };
        const until_change = self.mem.next_change_at -| self.mem.elapsed;
        const wait = @max(1, @min(until_change, self.cycle_limit -| self.cycles, max_idle_wait));
        return .{ .pc = self.pc, .cycles = @intCast(wait) };
    }

    /// Steps until PC reaches `target` or `max_cycles` have elapsed (checked
    /// between instructions). Returns the event that stopped execution early, or
    /// `.none`.
    pub fn runUntil(self: *Cpu, target: Address, max_cycles: u64) Error!Event {
        return if (self.history != null) self.runUntilLoop(target, max_cycles, true) else self.runUntilLoop(target, max_cycles, false);
    }

    inline fn runUntilLoop(self: *Cpu, target: Address, max_cycles: u64, comptime record: bool) Error!Event {
        self.attention = true;
        self.cycle_limit = max_cycles;
        while (self.pc != target and self.cycles < max_cycles) {
            const event = try @call(.always_inline, stepInline, .{ self, record });
            if (event != .none) return event;
        }
        return .none;
    }

    /// Steps until `max_cycles` have elapsed (checked between instructions).
    /// Returns the event that stopped execution early, or `.none`.
    ///
    /// Aligned to a cache line: the interpreter loop is inlined here, and its
    /// throughput moved by up to 6 % with the placement of unrelated code
    /// (seen on `mcan_echo` after a change in the trace bus, a path the bench
    /// never executes).
    pub fn run(self: *Cpu, max_cycles: u64) align(64) Error!Event {
        if (self.history != null) return self.runRecording(max_cycles);
        return self.runLoop(max_cycles, false);
    }

    /// `run` with the history on, kept out of line so that `run` stays the
    /// loop it was.
    noinline fn runRecording(self: *Cpu, max_cycles: u64) Error!Event {
        return self.runLoop(max_cycles, true);
    }

    inline fn runLoop(self: *Cpu, max_cycles: u64, comptime record: bool) Error!Event {
        self.attention = true;
        self.cycle_limit = max_cycles;
        while (self.cycles < max_cycles) {
            // Blocks do not handle repeats (RPT, RPTB): those step.
            if (!self.attention and self.rptc == null) {
                if (self.blockAt(self.pc)) |ops| {
                    const event = try self.runBlock(ops, max_cycles);
                    if (self.attention or self.mem.device_activity) {
                        if (try self.finishSlow()) return .debug_halt;
                    }
                    if (event != .none) return event;
                    continue;
                }
            }
            const event = try @call(.always_inline, stepInline, .{ self, record });
            if (event != .none) return event;
        }
        return .none;
    }

    // Blocks.

    /// Whether the instruction `opcode` ends a block: it may jump, set up a
    /// repeat, stop or run host code, so the next instruction is not always the
    /// following one in memory.
    fn endsBlock(comptime opcode: Op) bool {
        return switch (opcode) {
            .lb_imm22, .ffc_imm22, .lb_xar7, .lcr_imm22, .lcr_xarn, .lretr, .b_cond, .bf_cond, .sb_cond, .banz,
            .sbf_cond, .rptb_loc16, .rptb_imm16, .rpt_imm8, .rpt_loc16, .estop0, .hook, .native_call, .breakpoint, .intr, .trap,
            .iret, .itrap0, .itrap1, .lc_imm22, .lc_xar7, .lret, .lrete, .bar, .estop1, .reset, .loopz_loc16_imm16,
            .loopnz_loc16_imm16, .xb_al, .xb_pma_arpn, .xb_pma_cond, .xcall_al, .xcall_pma_arpn, .xcall_pma_cond,
            .xretc_cond, .xbanz, .xbanz_arpn, .dmov_loc16, .movad_t_loc16, .movdl_xt_loc32, .xmacd_loc16_pma => true,
            else => false,
        };
    }

    /// Whether the block ending with `opcode` goes on with the next one without
    /// returning to `run`: it left no repeat, event, host call or interrupt
    /// state change to handle there.
    fn chains(comptime opcode: Op) bool {
        // Chained plain calls would nest without bound.
        if (next_call != .always_tail) return false;
        return switch (opcode) {
            .rptb_loc16, .rptb_imm16, .rpt_imm8, .rpt_loc16, .estop0, .hook, .native_call, .breakpoint, .intr, .trap, .iret,
            .itrap0, .itrap1, .estop1, .lrete, .reset => false,
            else => true,
        };
    }

    /// Handler running `opcode` in a block. Cycles accumulate in `now` (held in a
    /// register from one handler to the next); the block ends after a branch or
    /// when `Memory.exit_at` is reached.
    fn handlerOf(comptime opcode: Op, comptime kind: BlockKind, comptime class: LocClass, comptime record: bool) Handler {
        return &struct {
            fn run(cpu: *Cpu, ops: [*]const BlockOp, now: u64) BlockExit {
                const op = &ops[0];
                // Instruction bodies read the PC, devices the time (the memory's
                // clock, and the CPU cycle count the time base is made of).
                cpu.pc = op.pc;
                cpu.mem.elapsed = now;
                cpu.cycles = now +% cpu.clock_delta;
                const outcome = (if (comptime kind == .repeated)
                    cpu.executeRepeated(opcode, class, &op.instr)
                else
                    cpu.executeAs(opcode, class, &op.instr)) catch |err| return cpu.blockFailed(op, now, err);
                const end = now + outcome.cycles;
                if (comptime record) {
                    if (outcome.pc != op.pc +% op.instr.size) cpu.history.?.push(.{
                        .cycle = now +% cpu.clock_delta,
                        .source = op.pc,
                        .target = outcome.pc,
                        .kind = comptime historyKind(opcode).?,
                    });
                }
                if (comptime kind != .repeat_prefix and endsBlock(opcode)) {
                    if (comptime !chains(opcode)) return cpu.blockEnd(outcome.pc, end, op.index + 1, outcome.event);
                    // Straight on to the block at the target, when it is decoded.
                    cpu.instructions += op.index + 1;
                    if (end >= cpu.mem.exit_at) return cpu.blockEnd(outcome.pc, end, 0, .none);
                    const next = cpu.cachedBlock(outcome.pc) orelse return cpu.blockEnd(outcome.pc, end, 0, .none);
                    return @call(next_call, next[0].handler, .{ cpu, next, end });
                }
                if (end >= cpu.mem.exit_at) return cpu.blockEnd(outcome.pc, end, op.index + 1, .none);
                return @call(next_call, ops[1].handler, .{ cpu, ops + 1, end });
            }
        }.run;
    }

    /// Handlers by kind and operation. The `.repeat_prefix` and `.repeated`
    /// ones only exist for the operations they apply to.
    const handler_table = blk: {
        @setEvalBranchQuota(1_000_000);
        const tags = std.meta.tags(Op);
        const classes = std.meta.tags(LocClass);
        var table: [std.meta.tags(BlockKind).len][classes.len][tags.len]Handler = undefined;
        for (tags) |tag| {
            for (classes) |class| {
                // Operations without a specialised body share the generic one.
                const used: LocClass = if (hasLoc(tag)) class else .any;
                table[@intFromEnum(BlockKind.plain)][@intFromEnum(class)][@intFromEnum(tag)] = handlerOf(tag, .plain, used, false);
                table[@intFromEnum(BlockKind.repeat_prefix)][@intFromEnum(class)][@intFromEnum(tag)] =
                    if (tag == .rpt_imm8 or tag == .rpt_loc16) handlerOf(tag, .repeat_prefix, used, false) else endHandler;
                table[@intFromEnum(BlockKind.repeated)][@intFromEnum(class)][@intFromEnum(tag)] =
                    if (tag.repeatable()) handlerOf(tag, .repeated, used, false) else endHandler;
            }
        }
        break :blk table;
    };

    /// Handlers of the control-transfer operations that push to the history,
    /// by addressing-mode class. The others have none and use `handler_table`.
    const history_table = blk: {
        @setEvalBranchQuota(1_000_000);
        const tags = std.meta.tags(Op);
        const classes = std.meta.tags(LocClass);
        var table: [classes.len][tags.len]?Handler = undefined;
        for (tags) |tag| {
            for (classes) |class| {
                const used: LocClass = if (hasLoc(tag)) class else .any;
                table[@intFromEnum(class)][@intFromEnum(tag)] =
                    if (historyKind(tag) != null) handlerOf(tag, .plain, used, true) else null;
            }
        }
        break :blk table;
    };

    /// What the control transfer `opcode` is in the history, null when it is
    /// not recorded there (interrupt entries are, from `enterInterrupt`).
    fn historyKind(comptime opcode: Op) ?history_mod.Kind {
        return switch (opcode) {
            .lb_imm22, .lb_xar7, .b_cond, .bf_cond, .sb_cond, .banz, .sbf_cond, .bar, .xb_al, .xb_pma_arpn,
            .xb_pma_cond, .xbanz, .xbanz_arpn => .branch,
            .lcr_imm22, .lcr_xarn, .lc_imm22, .lc_xar7, .ffc_imm22, .xcall_al, .xcall_pma_arpn, .xcall_pma_cond => .call,
            .lretr, .lret, .lrete, .xretc_cond => .ret,
            .iret => .interrupt_return,
            else => null,
        };
    }

    /// Handler of the op closing a block that stops short of a branch.
    fn endHandler(cpu: *Cpu, ops: [*]const BlockOp, now: u64) BlockExit {
        return cpu.blockEnd(ops[0].pc, now, ops[0].index, .none);
    }

    /// Ends the running block: PC and counters brought up to date, devices
    /// advanced when due. `done` instructions were executed.
    fn blockEnd(self: *Cpu, pc: Address, now: u64, done: u16, event: InstrEvent) BlockExit {
        self.pc = pc;
        self.cycles = now +% self.clock_delta;
        self.instructions += done;
        self.mem.elapsed = now;
        self.mem.advance(0);
        return switch (event) {
            .none => .none,
            .software_breakpoint => .software_breakpoint,
        };
    }

    /// `op` failed: the instructions before it are accounted for, it is counted
    /// as `step` does, and PC stays at it.
    fn blockFailed(self: *Cpu, op: *const BlockOp, now: u64, err: Error) BlockExit {
        @branchHint(.cold);
        self.cycles = now +% self.clock_delta;
        self.instructions += op.index + 1;
        self.mem.elapsed = now;
        self.mem.advance(0);
        self.block_error = err;
        return .failed;
    }

    /// The block starting at `pc`, decoded if needed. Null when the
    /// instruction at `pc` must be stepped.
    inline fn blockAt(self: *Cpu, pc: Address) ?[*]const BlockOp {
        const entry = &self.block_table[cacheIndex(pc, block_cache_len)];
        if (entry.pc != pc or entry.gen != self.page_gens[pc / memory.page_words]) self.buildBlock(entry, pc);
        if (entry.len == 0) return null;
        return self.block_pool[entry.first..].ptr;
    }

    /// Like `blockAt`, for a block that is already decoded and valid.
    inline fn cachedBlock(self: *Cpu, pc: Address) ?[*]const BlockOp {
        const entry = &self.block_table[cacheIndex(pc, block_cache_len)];
        if (entry.pc != pc or entry.gen != self.page_gens[pc / memory.page_words] or entry.len == 0) return null;
        return self.block_pool[entry.first..].ptr;
    }

    fn flushBlocks(self: *Cpu) void {
        self.block_stats.flushes += 1;
        self.block_table = @splat(.{});
        self.block_pool_used = 0;
    }

    /// Block cache miss: decodes the straight-line code at `pc` up to a branch,
    /// the end of its page or `block_max_len` instructions into `entry`.
    fn buildBlock(self: *Cpu, entry: *BlockEntry, pc: Address) void {
        @branchHint(.unlikely);
        self.block_stats.builds += 1;
        if (entry.pc != BlockEntry.invalid_pc) {
            if (entry.pc == pc) self.block_stats.stale += 1 else self.block_stats.conflicts += 1;
        }
        // Code outside plain memory is not tracked: always stepped.
        const gen = self.mem.codeGeneration(pc) orelse {
            entry.* = .{};
            return;
        };
        if (self.block_pool_used + block_max_len + 1 > block_pool_len) self.flushBlocks();
        const first = self.block_pool_used;
        const ops = self.block_pool[first..][0 .. block_max_len + 1];
        var len: u16 = 0;
        var at = pc;
        var ended = false;
        var after_prefix = false;
        while (len < block_max_len and !ended) {
            const instr = self.cachedInstructionAt(at) catch break;
            // IDLE may wait in place: always stepped (`executeIdle`).
            if (instr.op == .idle) break;
            // Only the generation of the first page is tracked.
            if (instr.size == 2 and (at +% 1) % memory.page_words == 0) break;
            const kind: BlockKind = if (after_prefix) .repeated else if (self.repeatFollows(at, instr)) .repeat_prefix else .plain;
            const class = @intFromEnum(LocClass.of(instr.loc));
            const handler = (if (self.history != null and kind == .plain) history_table[class][@intFromEnum(instr.op)] else null) orelse
                handler_table[@intFromEnum(kind)][class][@intFromEnum(instr.op)];
            ops[len] = .{ .handler = handler, .pc = at, .index = len, .instr = instr };
            len += 1;
            after_prefix = kind == .repeat_prefix;
            ended = kind == .plain and switch (instr.op) {
                inline else => |opcode| endsBlock(opcode),
            };
            at +%= instr.size;
            if (at % memory.page_words == 0) break;
        }
        if (len > 0 and !ended) {
            ops[len] = .{ .handler = endHandler, .pc = at, .index = len, .instr = .{ .op = .nop } };
            len += 1;
        }
        self.block_pool_used = first + len;
        entry.* = .{ .pc = pc, .gen = gen, .first = first, .len = len };
    }

    /// Whether `instr` at `at`, an RPT, is followed in the same page by an
    /// instruction it can repeat, so that both fit in a block.
    fn repeatFollows(self: *Cpu, at: Address, instr: Instruction) bool {
        if (instr.op != .rpt_imm8 and instr.op != .rpt_loc16) return false;
        const following = at +% 1;
        if (following % memory.page_words == 0) return false;
        const next = self.cachedInstructionAt(following) catch return false;
        const spans_pages = next.size == 2 and (following +% 1) % memory.page_words == 0;
        return !spans_pages and next.op.repeatable();
    }

    /// Runs the block `ops`, which must be valid, until it ends or `max_cycles`
    /// is reached.
    inline fn runBlock(self: *Cpu, ops: [*]const BlockOp, max_cycles: u64) Error!Event {
        const now = self.mem.elapsed;
        self.clock_delta = self.cycles -% now;
        self.mem.exit_at = @min(self.mem.next_change_at, now +| (max_cycles - self.cycles));
        return switch (ops[0].handler(self, ops, now)) {
            .none => .none,
            .software_breakpoint => .software_breakpoint,
            .failed => self.block_error,
        };
    }

    /// Packed in one register: `execute` and its error union are then returned
    /// without going through memory.
    const Outcome = packed struct(u64) { pc: Address, event: InstrEvent = .none, cycles: u41 };

    /// Runs the handler of hook `index`, at the entry of the function it
    /// replaces, then returns to the caller as LRETR.
    fn callHook(self: *Cpu, index: u16) Error!Outcome {
        const cycles = try self.hooks.?.call(self, index);
        const return_pc = self.rpc;
        const high = try self.pop16();
        const low = try self.pop16();
        self.rpc = @truncate(@as(u32, high) << 16 | low);
        return .{ .pc = return_pc, .cycles = @intCast(cycles) };
    }

    /// Runs the run-time support routine of slot `slot`, entered at PC. It runs
    /// natively when nothing can interrupt it before it returns: no device
    /// change and no cycle limit within its cycles. Otherwise its first
    /// instruction is executed and the rest interpreted.
    fn callNative(self: *Cpu, slot: u8) Error!Outcome {
        const found = &self.rts_matches.slots[slot];
        if (found.pc != self.pc or !found.current(self.page_gens)) {
            // Code written over the routine, or slot reused: decoded again.
            @branchHint(.cold);
            self.mem.invalidateCode(self.pc);
            self.instructions -%= 1;
            return .{ .pc = self.pc, .cycles = 0 };
        }
        const budget = @min(self.cycle_limit -| self.cycles, self.mem.next_change_at -| self.mem.elapsed);
        if (try rts.run(self, found.routine, budget)) |result| {
            self.rts_matches.native_runs += 1;
            self.instructions +%= result.instructions - 1;
            return .{ .pc = result.pc, .cycles = @intCast(result.cycles) };
        }
        self.rts_matches.interpreted_runs += 1;
        const words = try self.mem.fetch(self.pc);
        const first = decode_mod.decode(@truncate(words), @truncate(words >> 16)).?;
        return self.executeInterpreted(&first);
    }

    /// `execute`, out of line: `callNative` runs inside it.
    noinline fn executeInterpreted(self: *Cpu, i: *const Instruction) Error!Outcome {
        return self.execute(i);
    }

    /// Stops at a debugger breakpoint: PC stays on it, the instruction it
    /// stands for is neither executed nor counted.
    fn debugBreak(self: *Cpu) Outcome {
        @branchHint(.cold);
        self.instructions -%= 1;
        const user = if (self.breakpoints) |set| set.contains(self.pc) else false;
        self.mem.debug_halt = if (user) .breakpoint else .null_exec;
        self.attention = true;
        return .{ .pc = self.pc, .cycles = 0 };
    }

    /// Whether `opcode` has a loc16/loc32 operand (named after it): its block
    /// handlers are specialised by addressing-mode class.
    fn hasLoc(comptime opcode: Op) bool {
        const name = @tagName(opcode);
        return std.mem.indexOf(u8, name, "loc") != null or std.mem.indexOf(u8, name, "mem32") != null;
    }

    /// Whether `executeHotOp` handles `opcode` (the most frequent instructions).
    fn isHot(comptime opcode: Op) bool {
        return switch (opcode) {
            .subb_acc_imm8, .cmpl_acc_loc32, .movb_acc_imm8, .movl_acc_loc32, .movl_loc32_acc, .mov_ax_loc16,
            .cmpb_ax_imm8, .movb_ax_imm8, .mov_loc16_imm16, .mov_loc16_zero, .tbit_loc16_bit,
            .movb_loc16_imm8_cond, .movl_xarn_loc32, .movl_loc32_xarn, .movl_xarn_imm22, .movb_xarn_imm8,
            .movz_arn_loc16, .movl_loc32_p, .addb_sp_imm7, .subb_sp_imm7, .movw_dp_imm16, .lcr_imm22,
            .lcr_xarn, .lretr, .b_cond, .bf_cond, .sb_cond, .banz, .sbf_cond, .rpt_imm8, .nop => true,
            else => false,
        };
    }

    /// Handlers of the most frequent instructions, run first by `execute`.
    /// They live apart so that the run loop can inline them and skip the call
    /// into the large `execute`. Null for any other instruction.
    inline fn executeHot(self: *Cpu, i: *const Instruction) Error!?Outcome {
        @setEvalBranchQuota(100_000);
        switch (i.op) {
            inline else => |opcode| {
                if (comptime !isHot(opcode)) return null;
                return try self.executeHotOp(opcode, .any, i);
            },
        }
    }

    /// `executeHot` for the hot instruction `opcode`, known at compile time: the
    /// block handlers (`handlerOf`) get one specialised copy each.
    inline fn executeHotOp(self: *Cpu, comptime opcode: Op, comptime class: LocClass, i: *const Instruction) Error!Outcome {
        const next: Address = self.pc +% i.size;
        var new_pc = next;
        var cyc: u64 = 1;

        switch (opcode) {
            .subb_acc_imm8 => self.acc = self.addSub32(self.acc, i.imm, 0, true),
            .cmpl_acc_loc32 => {
                const v = try self.readLoc32As(class, i.loc);
                self.compare(@as(i32, @bitCast(self.acc)), @as(i32, @bitCast(v)), self.acc, v);
            },
            .movb_acc_imm8 => {
                self.acc = i.imm;
                self.setNz32(self.acc);
            },
            .movl_acc_loc32 => {
                self.acc = try self.readLoc32As(class, i.loc);
                self.setNz32(self.acc);
            },
            .movl_loc32_acc => try self.store32(try self.resolveAs(class, i.loc, .w32), self.acc),
            .mov_ax_loc16 => {
                const x = try self.readLoc16As(class, i.loc);
                self.setAx(i.reg, x);
                self.setNz16(x);
            },
            .cmpb_ax_imm8 => {
                const v = self.getAx(i.reg);
                self.compare(@as(i16, @bitCast(v)), i.imm, v, i.imm);
            },
            .movb_ax_imm8 => {
                self.setAx(i.reg, @truncate(i.imm));
                self.st0.n = false;
                self.st0.z = i.imm == 0;
            },
            .mov_loc16_imm16 => try self.store16(try self.resolveAs(class, i.loc, .w16), @truncate(i.imm)),
            .mov_loc16_zero => try self.store16(try self.resolveAs(class, i.loc, .w16), 0),
            .tbit_loc16_bit => {
                const v = try self.readLoc16As(class, i.loc);
                self.st0.tc = (v >> @intCast(i.imm)) & 1 != 0;
            },
            .movb_loc16_imm8_cond => {
                // The addressing mode is applied whether the condition holds or not.
                const op = try self.resolveAs(class, i.loc, .w16);
                if (self.condition(i.cond)) try self.store16(op, @truncate(i.imm));
            },
            // Auxiliary registers.
            .movl_xarn_loc32 => self.xar[i.reg] = try self.readLoc32As(class, i.loc),
            .movl_loc32_xarn => try self.store32(try self.resolveAs(class, i.loc, .w32), self.xar[i.reg]),
            .movl_xarn_imm22, .movb_xarn_imm8 => self.xar[i.reg] = i.imm,
            .movz_arn_loc16 => self.xar[i.reg] = try self.readLoc16As(class, i.loc),
            .movl_loc32_p => try self.store32(try self.resolveAs(class, i.loc, .w32), self.p),
            // SP, DP.
            .addb_sp_imm7 => self.sp +%= @intCast(i.imm),
            .subb_sp_imm7 => self.sp -%= @intCast(i.imm),
            .movw_dp_imm16 => self.dp = @truncate(i.imm),
            .lcr_imm22, .lcr_xarn => {
                try self.push16(@truncate(self.rpc));
                try self.push16(@truncate(self.rpc >> 16));
                self.rpc = next;
                new_pc = if (opcode == .lcr_imm22) @truncate(i.imm) else @truncate(self.xar[i.reg]);
                cyc = 4;
            },
            .lretr => {
                new_pc = self.rpc;
                const high = try self.pop16();
                const low = try self.pop16();
                self.rpc = @truncate(@as(u32, high) << 16 | low);
                cyc = 4;
            },
            .b_cond, .bf_cond => {
                const taken = self.condition(i.cond);
                if (taken) new_pc = self.relative(@as(i16, @bitCast(@as(u16, @truncate(i.imm)))));
                // BF always costs 4 cycles; B costs 7 when taken, 4 otherwise.
                cyc = if (opcode == .b_cond and taken) 7 else 4;
            },
            .sb_cond => {
                const taken = self.condition(i.cond);
                if (taken) new_pc = self.relative(@as(i8, @bitCast(@as(u8, @truncate(i.imm)))));
                // The reference gives 7 cycles for a taken branch, except for UNC (4).
                cyc = if (taken and i.cond != 0xF) 7 else 4;
            },
            .banz => {
                const taken = self.ar(i.reg) != 0;
                if (taken) new_pc = self.relative(@as(i16, @bitCast(@as(u16, @truncate(i.imm)))));
                self.setAr(i.reg, self.ar(i.reg) -% 1);
                cyc = if (taken) 4 else 2;
            },
            .sbf_cond => {
                if (self.condition(i.cond)) new_pc = self.relative(@as(i8, @bitCast(@as(u8, @truncate(i.imm)))));
                cyc = 4;
            },
            .rpt_imm8 => self.rptc = @truncate(i.imm),
            .nop => _ = try self.resolveAs(class, i.loc, .w16),
            else => unreachable,
        }

        return .{ .pc = new_pc, .cycles = @intCast(cyc) };
    }

    inline fn execute(self: *Cpu, i: *const Instruction) Error!Outcome {
        return try self.executeHot(i) orelse self.executeRest(i);
    }

    /// Executes a decoded instruction located at PC, other than those of `executeHot`. Leaves PC and the cycle
    /// counter untouched: returns the next PC and the cycles spent instead.
    fn executeRest(self: *Cpu, i: *const Instruction) Error!Outcome {
        @setEvalBranchQuota(100_000);
        switch (i.op) {
            inline else => |opcode| {
                if (comptime isHot(opcode)) unreachable;
                return self.executeRestOp(opcode, .any, i);
            },
        }
    }

    /// `executeRest` for `opcode`, known at compile time.
    inline fn executeRestOp(self: *Cpu, comptime opcode: Op, comptime class: LocClass, i: *const Instruction) Error!Outcome {
        const next: Address = self.pc +% i.size;
        var new_pc = next;
        var cyc: u64 = 1;
        var event: InstrEvent = .none;

        switch (opcode) {
            .subb_acc_imm8, .cmpl_acc_loc32, .movb_acc_imm8, .movl_acc_loc32, .movl_loc32_acc, .mov_ax_loc16,
            .cmpb_ax_imm8, .movb_ax_imm8, .mov_loc16_imm16, .mov_loc16_zero, .tbit_loc16_bit,
            .movb_loc16_imm8_cond, .movl_xarn_loc32, .movl_loc32_xarn, .movl_xarn_imm22, .movb_xarn_imm8,
            .movz_arn_loc16, .movl_loc32_p, .addb_sp_imm7, .subb_sp_imm7, .movw_dp_imm16, .lcr_imm22,
            .lcr_xarn, .lretr, .b_cond, .bf_cond, .sb_cond, .banz, .sbf_cond, .rpt_imm8, .nop
            => unreachable, // Handled by `executeHot`.
            // ACC arithmetic.
            .add_acc_imm16_shift => self.acc = self.addSub32(self.acc, self.extend16(@truncate(i.imm)) << i.shift, 0, false),
            .addb_acc_imm8 => self.acc = self.addSub32(self.acc, i.imm, 0, false),
            .addl_acc_loc32 => self.acc = self.addSub32(self.acc, try self.readLoc32As(class, i.loc), 0, false),
            .subl_acc_loc32 => self.acc = self.addSub32(self.acc, try self.readLoc32As(class, i.loc), 0, true),
            .subl_loc32_acc => {
                const op = try self.resolveAs(class, i.loc, .w32);
                try self.write32(op, self.addSub32(try self.read32(op), self.acc, 0, true));
            },
            .addu_acc_loc16 => self.acc = self.addSub32(self.acc, try self.readLoc16As(class, i.loc), 0, false),
            .addcu_acc_loc16 => self.acc = self.addSub32(self.acc, try self.readLoc16As(class, i.loc), @intFromBool(self.st0.c), false),
            .subu_acc_loc16 => self.acc = self.addSub32(self.acc, try self.readLoc16As(class, i.loc), 0, true),
            .subcu_acc_loc16 => {
                // Conditional subtract step of unsigned division.
                self.subcuStep(try self.readLoc16As(class, i.loc));
                self.setNz32(self.acc);
            },
            .mov_acc_imm16_shift => {
                self.acc = self.extend16(@truncate(i.imm)) << i.shift;
                self.setNz32(self.acc);
            },
            .mov_acc_loc16_shift => {
                const v = self.extend16(try self.readLoc16As(class, i.loc));
                self.acc = v << i.shift;
                self.setNz32(self.acc);
            },
            .movu_acc_loc16 => {
                self.acc = try self.readLoc16As(class, i.loc);
                self.st0.n = false;
                self.st0.z = self.acc == 0;
            },
            .mpyu_acc_t_loc16 => {
                const x = try self.readLoc16As(class, i.loc);
                self.acc = @as(u32, self.t()) * x;
                self.setNz32(self.acc);
            },
            .lsl_acc_imm => {
                const s: u5 = @intCast(i.shift - 1);
                self.st0.c = (self.acc << s) & 0x8000_0000 != 0;
                self.acc = (self.acc << s) << 1;
                self.setNz32(self.acc);
            },
            .sfr_acc_imm => {
                const s: u5 = @intCast(i.shift - 1);
                self.st0.c = (self.acc >> s) & 1 != 0;
                self.acc = if (self.st0.sxm)
                    @bitCast((@as(i32, @bitCast(self.acc)) >> s) >> 1)
                else
                    (self.acc >> s) >> 1;
                self.setNz32(self.acc);
            },
            .lsll_acc_t, .lsrl_acc_t => {
                const s: u5 = @truncate(self.t());
                if (s == 0) {
                    self.st0.c = false;
                } else if (opcode == .lsll_acc_t) {
                    self.st0.c = (self.acc << (s - 1)) & 0x8000_0000 != 0;
                    self.acc <<= s;
                } else {
                    self.st0.c = (self.acc >> (s - 1)) & 1 != 0;
                    self.acc >>= s;
                }
                self.setNz32(self.acc);
            },
            .neg_acc => {
                if (self.acc == 0x8000_0000) {
                    self.st0.v = true;
                    if (self.st0.ovm) self.acc = 0x7FFF_FFFF;
                } else {
                    self.acc = 0 -% self.acc;
                }
                self.st0.c = self.acc == 0;
                self.setNz32(self.acc);
            },
            .not_acc => {
                self.acc = ~self.acc;
                self.setNz32(self.acc);
            },
            .sat_acc => {
                const ovc = self.st0.ovc;
                if (ovc > 0) self.acc = 0x7FFF_FFFF;
                if (ovc < 0) self.acc = 0x8000_0000;
                self.st0.v = ovc != 0;
                self.st0.ovc = 0;
                self.st0.c = false;
                self.setNz32(self.acc);
            },
            .test_acc => self.setNz32(self.acc),
            .norm_acc_xarn => {
                const top = self.acc >> 30;
                if (self.acc != 0 and (top == 0 or top == 3)) {
                    self.acc <<= 1;
                    self.st0.tc = false;
                    if (i.imm == 1) self.xar[i.reg] +%= 1 else self.xar[i.reg] -%= 1;
                } else {
                    self.st0.tc = true;
                }
                self.setNz32(self.acc);
                cyc = 4;
            },

            // ACC arithmetic and logic (extended set).
            .addcl_acc_loc32 => self.acc = self.addSub32(self.acc, try self.readLoc32As(class, i.loc), @intFromBool(self.st0.c), false),
            .addl_loc32_acc => {
                const op = try self.resolveAs(class, i.loc, .w32);
                try self.write32(op, self.addSub32(try self.read32(op), self.acc, 0, false));
            },
            .subbl_acc_loc32 => self.acc = self.addSub32(self.acc, try self.readLoc32As(class, i.loc), @intFromBool(!self.st0.c), true),
            .subcul_acc_loc32 => {
                // Conditional subtract step of 32-bit unsigned division.
                self.subculStep(try self.readLoc32As(class, i.loc));
                self.setNz32(self.acc);
            },
            .sub_acc_imm16_shift => self.acc = self.addSub32(self.acc, self.extend16(@truncate(i.imm)) << i.shift, 0, true),
            .or_acc_loc16, .xor_acc_loc16 => {
                const x: u32 = try self.readLoc16As(class, i.loc);
                self.acc = if (opcode == .or_acc_loc16) self.acc | x else self.acc ^ x;
                self.setNz32(self.acc);
            },
            .abs_acc => {
                if (self.acc & 0x8000_0000 != 0) self.acc = self.negate32(self.acc);
                self.st0.c = false;
                self.setNz32(self.acc);
            },
            .abstc_acc => {
                if (self.acc & 0x8000_0000 != 0) {
                    self.acc = self.negate32(self.acc);
                    self.st0.tc = !self.st0.tc;
                }
                self.st0.c = false;
                self.setNz32(self.acc);
            },
            .negtc_acc => {
                if (self.st0.tc) {
                    self.acc = self.negate32(self.acc);
                    self.st0.c = self.acc == 0;
                }
                self.setNz32(self.acc);
            },
            .csb_acc => {
                // T = number of sign bits - 1.
                const negative = self.acc & 0x8000_0000 != 0;
                const sign_bits: u16 = @clz(if (negative) ~self.acc else self.acc);
                self.setT(sign_bits - 1);
                self.st0.tc = negative;
                self.setNz32(self.acc);
            },
            .rol_acc => {
                const carry_out = self.acc & 0x8000_0000 != 0;
                self.acc = self.acc << 1 | @intFromBool(self.st0.c);
                self.st0.c = carry_out;
                self.setNz32(self.acc);
            },
            .ror_acc => {
                const carry_out = self.acc & 1 != 0;
                self.acc = self.acc >> 1 | @as(u32, @intFromBool(self.st0.c)) << 31;
                self.st0.c = carry_out;
                self.setNz32(self.acc);
            },
            .asrl_acc_t => {
                const s: u5 = @truncate(self.t());
                self.st0.c = s != 0 and (self.acc >> (s -% 1)) & 1 != 0;
                self.acc = @bitCast(@as(i32, @bitCast(self.acc)) >> s);
                self.setNz32(self.acc);
            },
            .movl_loc32_acc_cond => {
                // The addressing mode is applied whether the condition holds or not.
                const op = try self.resolveAs(class, i.loc, .w32);
                if (self.condition(i.cond)) try self.store32(op, self.acc);
            },

            // ACC:P.
            .asr64_imm, .asr64_t, .lsl64_imm, .lsl64_t, .lsr64_imm, .lsr64_t => {
                const s: u6 = switch (opcode) {
                    .asr64_t, .lsl64_t, .lsr64_t => @truncate(self.t()),
                    else => @intCast(i.shift),
                };
                const v = self.accP();
                var result = v;
                self.st0.c = false;
                if (s != 0) switch (opcode) {
                    .lsl64_imm, .lsl64_t => {
                        self.st0.c = (v << (s - 1)) & (1 << 63) != 0;
                        result = v << s;
                    },
                    .lsr64_imm, .lsr64_t => {
                        self.st0.c = (v >> (s - 1)) & 1 != 0;
                        result = v >> s;
                    },
                    else => {
                        self.st0.c = (v >> (s - 1)) & 1 != 0;
                        result = @bitCast(@as(i64, @bitCast(v)) >> s);
                    },
                };
                self.setAccP(result);
            },
            .neg64 => {
                const v = self.accP();
                var result = 0 -% v;
                if (v == 1 << 63) {
                    self.st0.v = true;
                    result = if (self.st0.ovm) std.math.maxInt(i64) else v;
                }
                self.st0.c = result == 0;
                self.setAccP(result);
            },
            .cmp64 => {
                // V marks an ACC that overflowed: its sign bit is then inverted.
                const sign = self.acc & 0x8000_0000 != 0;
                self.st0.n = if (self.st0.v) !sign else sign;
                self.st0.z = self.accP() == 0;
                self.st0.v = false;
            },
            .sat64 => {
                const ovc = self.st0.ovc;
                if (ovc > 0) self.setAccP(0x7FFF_FFFF_FFFF_FFFF);
                if (ovc < 0) self.setAccP(0x8000_0000_0000_0000);
                self.st0.v = ovc != 0;
                self.st0.ovc = 0;
                self.st0.c = false;
                self.st0.n = self.acc & 0x8000_0000 != 0;
                self.st0.z = self.accP() == 0;
            },
            // OVC = loc16(15:10).
            .mov_ovc_loc16 => self.st0.ovc = @bitCast(@as(u6, @truncate(try self.readLoc16As(class, i.loc) >> 10))),
            .movb_ax_lsb_loc16 => {
                const x: u16 = try self.readByteLoc16(i.loc);
                self.setAx(i.reg, x);
                self.setNz16(x);
            },
            // AX.MSB = byte, AX.LSB kept.
            .movb_ax_msb_loc16 => {
                const x: u16 = @as(u16, try self.readByteLoc16(i.loc)) << 8 | (self.getAx(i.reg) & 0x00FF);
                self.setAx(i.reg, x);
                self.setNz16(x);
            },
            .movb_loc16_ax_lsb => try self.writeByteLoc16(i.loc, @truncate(self.getAx(i.reg))),
            .zapa => {
                self.acc = 0;
                self.p = 0;
                self.st0.ovc = 0;
                // SPRU430F lists "N set, Z cleared"; the flags here follow the
                // zero result instead.
                self.st0.n = false;
                self.st0.z = true;
            },

            // AX (extended set).
            .neg_ax => {
                const v = self.getAx(i.reg);
                if (v == 0x8000) self.st0.v = true;
                const r: u16 = if (v == 0x8000) v else 0 -% v;
                self.st0.c = r == 0;
                self.setAx(i.reg, r);
                self.setNz16(r);
            },
            .xorb_ax_imm8 => {
                const r = self.getAx(i.reg) ^ @as(u16, @truncate(i.imm));
                self.setAx(i.reg, r);
                self.setNz16(r);
            },

            // loc16 destination (extended set).
            .mov_loc16_p => try self.store16(try self.resolveAs(class, i.loc, .w16), @truncate(self.productShifted())),
            .mov_loc16_t => try self.store16(try self.resolveAs(class, i.loc, .w16), self.t()),
            .add_loc16_ax => {
                const op = try self.resolveAs(class, i.loc, .w16);
                try self.write16(op, self.addSub16(try self.read16(op), self.getAx(i.reg), false));
            },
            .sub_loc16_ax => {
                const op = try self.resolveAs(class, i.loc, .w16);
                try self.write16(op, self.addSub16(try self.read16(op), self.getAx(i.reg), true));
            },
            .xor_loc16_ax => {
                const op = try self.resolveAs(class, i.loc, .w16);
                const r = try self.read16(op) ^ self.getAx(i.reg);
                try self.write16(op, r);
                self.setNz16(r);
            },
            .push_loc16 => {
                try self.push16(try self.readLoc16As(class, i.loc));
                cyc = 2;
            },
            .pop_loc16 => {
                // SP is decremented first: SP-relative modes see the new SP.
                const v = try self.pop16();
                try self.store16(try self.resolveAs(class, i.loc, .w16), v);
                cyc = 2;
            },
            .pread, .pwrite => {
                // A repeated PREAD/PWRITE walks program memory from XAR7 through a
                // shadow copy: XAR7 itself is left unchanged.
                const prog: Address = @truncate(self.xar[7] +% self.rpt_index);
                if (opcode == .pread) {
                    const v = try self.mem.read16(prog);
                    try self.store16(try self.resolveAs(class, i.loc, .w16), v);
                } else {
                    try self.mem.write16(prog, try self.readLoc16As(class, i.loc));
                }
                cyc = 2;
            },
            // Same timing assumed as the 16-bit MOV *(0:16bit) forms (not in SPRU430F).
            .movl_abs16_loc32 => {
                const v = try self.readLoc32As(class, i.loc);
                try self.mem.write32(@truncate(i.imm), v);
                cyc = 2;
            },
            .movl_loc32_abs16 => {
                const op = try self.resolveAs(class, i.loc, .w32);
                try self.write32(op, try self.mem.read32(@truncate(i.imm)));
                cyc = 2;
            },

            // P, XT (extended set).
            .movl_xt_loc32 => self.xt = try self.readLoc32As(class, i.loc),
            .movl_loc32_xt => try self.store32(try self.resolveAs(class, i.loc, .w32), self.xt),
            .movp_t_loc16 => {
                self.setT(try self.readLoc16As(class, i.loc));
                self.acc = self.productShifted();
                self.setNz32(self.acc);
            },
            .push_p => {
                try self.mem.write32(self.sp, self.p);
                self.sp +%= 2;
            },
            .pop_p => {
                self.sp -%= 2;
                self.p = try self.mem.read32(self.sp);
            },
            .addul_p_loc32 => self.p = self.addSubUnsigned32(self.p, try self.readLoc32As(class, i.loc), false),
            .subul_p_loc32 => self.p = self.addSubUnsigned32(self.p, try self.readLoc32As(class, i.loc), true),

            // Multiplications.
            .mpy_acc_t_loc16 => {
                const x: i16 = @bitCast(try self.readLoc16As(class, i.loc));
                self.acc = @bitCast(@as(i32, @as(i16, @bitCast(self.t()))) * x);
                self.setNz32(self.acc);
            },
            .mpyb_p_t_imm8 => self.p = @bitCast(@as(i32, @as(i16, @bitCast(self.t()))) * @as(i32, @intCast(i.imm))),
            .impyl_acc_xt_loc32 => {
                const x: i32 = @bitCast(try self.readLoc32As(class, i.loc));
                self.acc = @bitCast(@as(i32, @bitCast(self.xt)) *% x);
                self.setNz32(self.acc);
                cyc = 2;
            },
            .impyl_p_xt_loc32 => {
                const x: i32 = @bitCast(try self.readLoc32As(class, i.loc));
                self.p = self.productBits(@as(i64, @as(i32, @bitCast(self.xt))) * x);
            },
            .impyxul_p_xt_loc32 => {
                const x = try self.readLoc32As(class, i.loc);
                self.p = self.productBits(@as(i64, @as(i32, @bitCast(self.xt))) * @as(i64, x));
            },
            .qmpyul_p_xt_loc32 => {
                const x = try self.readLoc32As(class, i.loc);
                self.p = @truncate((@as(u64, self.xt) * x) >> 32);
            },

            // AX.
            .add_ax_loc16 => self.setAx(i.reg, self.addSub16(self.getAx(i.reg), try self.readLoc16As(class, i.loc), false)),
            .sub_ax_loc16 => self.setAx(i.reg, self.addSub16(self.getAx(i.reg), try self.readLoc16As(class, i.loc), true)),
            .and_ax_loc16, .or_ax_loc16, .xor_ax_loc16 => {
                const x = try self.readLoc16As(class, i.loc);
                const v = self.getAx(i.reg);
                const r = switch (opcode) {
                    .and_ax_loc16 => v & x,
                    .or_ax_loc16 => v | x,
                    else => v ^ x,
                };
                self.setAx(i.reg, r);
                self.setNz16(r);
            },
            .cmp_ax_loc16 => {
                const x = try self.readLoc16As(class, i.loc);
                const v = self.getAx(i.reg);
                self.compare(@as(i16, @bitCast(v)), @as(i16, @bitCast(x)), v, x);
            },
            .and_ax_loc16_imm16 => {
                const x = try self.readLoc16As(class, i.loc);
                const r = x & @as(u16, @truncate(i.imm));
                self.setAx(i.reg, r);
                self.setNz16(r);
            },
            .addb_ax_imm8s => {
                const imm: u16 = @bitCast(@as(i16, @as(i8, @bitCast(@as(u8, @truncate(i.imm))))));
                self.setAx(i.reg, self.addSub16(self.getAx(i.reg), imm, false));
            },
            .andb_ax_imm8, .orb_ax_imm8 => {
                const v = self.getAx(i.reg);
                const r = if (opcode == .andb_ax_imm8) v & @as(u16, @truncate(i.imm)) else v | @as(u16, @truncate(i.imm));
                self.setAx(i.reg, r);
                self.setNz16(r);
            },
            .lsl_ax_imm => {
                const v: u32 = self.getAx(i.reg);
                const shifted = v << i.shift;
                self.st0.c = shifted & 0x1_0000 != 0;
                self.setAx(i.reg, @truncate(shifted));
                self.setNz16(@truncate(shifted));
            },
            .lsr_ax_imm => {
                const v: u32 = self.getAx(i.reg);
                self.st0.c = (v >> (i.shift - 1)) & 1 != 0;
                const r: u16 = @truncate(v >> i.shift);
                self.setAx(i.reg, r);
                self.setNz16(r);
            },

            // loc16 destination.
            .mov_loc16_ax => try self.store16(try self.resolveAs(class, i.loc, .w16), self.getAx(i.reg)),
            .and_loc16_ax, .or_loc16_ax => {
                const op = try self.resolveAs(class, i.loc, .w16);
                const x = try self.read16(op);
                const r = if (opcode == .and_loc16_ax) x & self.getAx(i.reg) else x | self.getAx(i.reg);
                try self.write16(op, r);
                self.setNz16(r);
            },
            .add_loc16_imm16s => {
                const op = try self.resolveAs(class, i.loc, .w16);
                // V is cleared when there is no overflow, unlike other 16-bit adds.
                self.st0.v = false;
                try self.write16(op, self.addSub16(try self.read16(op), @truncate(i.imm), false));
            },
            .and_loc16_imm16, .or_loc16_imm16, .xor_loc16_imm16 => {
                const op = try self.resolveAs(class, i.loc, .w16);
                const x = try self.read16(op);
                const imm: u16 = @truncate(i.imm);
                const r = switch (opcode) {
                    .and_loc16_imm16 => x & imm,
                    .or_loc16_imm16 => x | imm,
                    else => x ^ imm,
                };
                try self.write16(op, r);
                self.setNz16(r);
            },
            .inc_loc16 => {
                const op = try self.resolveAs(class, i.loc, .w16);
                try self.write16(op, self.addSub16(try self.read16(op), 1, false));
            },
            .mov_loc16_arn => try self.store16(try self.resolveAs(class, i.loc, .w16), self.ar(i.reg)),
            .mov_loc16_acc_shift => try self.store16(try self.resolveAs(class, i.loc, .w16), @truncate(self.acc << i.shift)),
            .movh_loc16_p => try self.store16(try self.resolveAs(class, i.loc, .w16), @truncate(self.productShifted() >> 16)),
            // A repeated `*(0:16bit)` operand is post-incremented at each repetition.
            .mov_abs16_loc16 => {
                const v = try self.readLoc16As(class, i.loc);
                try self.mem.write16(@as(u16, @truncate(i.imm +% self.rpt_index)), v);
                cyc = 2;
            },
            .mov_loc16_abs16 => {
                const op = try self.resolveAs(class, i.loc, .w16);
                try self.write16(op, try self.mem.read16(@as(u16, @truncate(i.imm +% self.rpt_index))));
                cyc = 2;
            },

            .movb_arn_imm8 => self.setAr(i.reg, @truncate(i.imm)),
            .addb_xarn_imm7 => self.xar[i.reg] +%= i.imm,
            .subb_xarn_imm7 => self.xar[i.reg] -%= i.imm,

            // P, XT.
            .mov_pl_loc16 => try self.write16(.{ .reg16 = .pl }, try self.readLoc16As(class, i.loc)),
            .mov_ph_loc16 => try self.write16(.{ .reg16 = .ph }, try self.readLoc16As(class, i.loc)),
            .mov_t_loc16 => try self.write16(.{ .reg16 = .th }, try self.readLoc16As(class, i.loc)),
            .movl_p_loc32 => self.p = try self.readLoc32As(class, i.loc),
            .movl_p_acc => self.p = self.acc,

            .asp => {
                self.st1.spa = self.sp & 1 != 0;
                if (self.st1.spa) self.sp +%= 1;
            },
            .nasp => if (self.st1.spa) {
                self.sp -%= 1;
                self.st1.spa = false;
            },
            .push_dp => try self.push16(self.dp),
            .pop_dp => self.dp = try self.pop16(),
            .movz_dp_imm10 => self.dp = @truncate(i.imm),
            .mov_dp_imm10 => self.dp = (self.dp & 0xFC00) | @as(u16, @truncate(i.imm)),

            // Status and modes.
            .setc_mode, .clrc_mode => {
                const set = opcode == .setc_mode;
                const mask: u8 = @truncate(i.imm);
                var st0: u16 = @bitCast(self.st0);
                var st1: u16 = @bitCast(self.st1);
                // Mode bits 0-3: SXM, OVM, TC, C (ST0 bits 0-3).
                // Mode bits 4-7: INTM, DBGM, PAGE0, VMAP (ST1 bits 0-3).
                const st0_mask: u16 = mask & 0xF;
                const st1_mask: u16 = mask >> 4;
                if (set) {
                    st0 |= st0_mask;
                    st1 |= st1_mask;
                } else {
                    st0 &= ~st0_mask;
                    st1 &= ~st1_mask;
                }
                self.st0 = @bitCast(st0);
                self.st1 = @bitCast(st1);
                // Touching INTM or DBGM costs one more cycle.
                if (mask & 0x30 != 0) cyc = 2;
                if (mask & 0x10 != 0) self.interruptStateChanged();
            },
            .setc_st1, .clrc_st1 => {
                const mask: u16 = @truncate(i.imm);
                const st1: u16 = @bitCast(self.st1);
                self.st1 = @bitCast(if (opcode == .setc_st1) st1 | mask else st1 & ~mask);
                if (mask & (decode_mod.st1_objmode | decode_mod.st1_m0m1map) != 0) cyc = 5;
            },
            .clrc_ovc => self.st0.ovc = 0,
            .spm => self.st0.pm = @truncate(i.imm),
            .eallow, .edis => {
                self.st1.eallow = opcode == .eallow;
                cyc = 4;
            },

            // Program flow.
            .lb_imm22 => {
                new_pc = @truncate(i.imm);
                cyc = 4;
            },
            .rptb_loc16, .rptb_imm16 => {
                // The block is executed count + 1 times. Cycle counts as given for
                // the FPU instruction set: 1 cycle with an immediate count, 4 with
                // a loc16 count.
                const count: u16 = if (opcode == .rptb_imm16) @truncate(i.imm >> 8) else try self.readLoc16As(class, i.loc);
                self.rptb = .{ .start = next, .end = next +% @as(Address, @truncate(i.imm & 0x7F)), .count = count };
                self.attention = true;
                cyc = if (opcode == .rptb_imm16) 1 else 4;
            },
            // Repeat count read from loc16: 4 cycles (SPRU430), against 1 for RPT #8bit.
            .rpt_loc16 => {
                self.rptc = try self.readLoc16As(class, i.loc);
                cyc = 4;
            },
            .hook => return self.callHook(@intCast(i.imm)),
            .native_call => return self.callNative(@intCast(i.imm)),
            .breakpoint => return self.debugBreak(),
            .estop0 => {
                event = .software_breakpoint;
                cyc = 4;
            },

            // FPU.
            .mov32_rah_mem32 => {
                const v = try self.readLoc32As(class, i.loc);
                // UNC and UNCF are unconditional; only UNCF updates the flags.
                if (self.fpuCondition(i.cond)) {
                    self.rh[i.reg] = v;
                    if (i.cond == 0xF) self.setFpuMoveFlags(v);
                }
            },
            .mov32_mem32_rah => try self.write32(try self.resolveAs(class, i.loc, .w32), self.rh[i.reg]),
            .mov32_rah_reg => self.rh[i.reg] = try self.readLoc32As(class, i.loc),
            .mov32_reg_rah => try self.store32(try self.resolveAs(class, i.loc, .w32), self.rh[i.reg]),
            .ui32tof32_rah_mem32 => {
                const v = try self.readLoc32As(class, i.loc);
                self.rh[i.reg] = self.finishF32(@floatFromInt(v), @floatFromInt(v));
            },
            .f32toui32 => self.rh[i.reg] = floatToInt(u32, @trunc(fpuOperand(self.rh[i.reg2]))),
            .addf32_imm => self.rh[i.reg] = self.arithF32(.add, fpuOperand(self.rh[i.reg2]), floatHi(i.imm)),
            .subf32_imm => self.rh[i.reg] = self.arithF32(.sub, floatHi(i.imm), fpuOperand(self.rh[i.reg2])),
            .mpyf32_imm => self.rh[i.reg] = self.arithF32(.mul, fpuOperand(self.rh[i.reg2]), floatHi(i.imm)),
            .mpyf32 => self.rh[i.reg] = self.arithF32(.mul, fpuOperand(self.rh[i.reg2]), fpuOperand(self.rh[i.reg3])),
            .subf32 => self.rh[i.reg] = self.arithF32(.sub, fpuOperand(self.rh[i.reg2]), fpuOperand(self.rh[i.reg3])),
            .cmpf32_imm => self.compareF32(fpuOperand(self.rh[i.reg]), floatHi(i.imm)),
            .cmpf32 => self.compareF32(fpuOperand(self.rh[i.reg]), fpuOperand(self.rh[i.reg2])),
            .moviz => self.rh[i.reg] = i.imm << 16,
            .movst0 => {
                // Mask bits: LVF, LUF, NF, NI, ZF, ZI, -, TF.
                const mask: u8 = @truncate(i.imm);
                const f = self.stf;
                if (mask & 0x80 != 0) self.st0.tc = f.tf;
                if (mask & 0x10 != 0) self.st0.z = f.zf;
                if (mask & 0x04 != 0) self.st0.n = f.nf;
                if (mask & 0x20 != 0) self.st0.z = f.zi;
                if (mask & 0x08 != 0) self.st0.n = f.ni;
                if (mask & 0x03 != 0 and (f.lvf or f.luf)) self.st0.v = true;
            },
            .setflg => self.setStfFlags(i.imm),
            .mov32_rah_rbh => if (self.fpuCondition(i.cond)) {
                const v = self.rh[i.reg2];
                self.rh[i.reg] = v;
                if (i.cond == 0xF) self.setFpuMoveFlags(v);
            },
            .movxi => self.rh[i.reg] = (self.rh[i.reg] & 0xFFFF_0000) | (i.imm & 0xFFFF),
            .absf32 => {
                const v = self.rh[i.reg2] & 0x7FFF_FFFF;
                self.rh[i.reg] = v;
                self.stf.nf = false;
                self.stf.zf = v & 0x7F80_0000 == 0;
            },
            // RaH = -RbH when the condition holds, RbH otherwise.
            .negf32 => if (self.fpuCondition(i.cond)) {
                const v = self.rh[i.reg2] ^ 0x8000_0000;
                self.rh[i.reg] = v;
                if (i.cond == 0xF) {
                    self.stf.zf = v & 0x7F80_0000 == 0;
                    self.stf.nf = !self.stf.zf and v & 0x8000_0000 != 0;
                }
            } else {
                self.rh[i.reg] = self.rh[i.reg2];
            },
            .addf32 => self.rh[i.reg] = self.arithF32(.add, fpuOperand(self.rh[i.reg2]), fpuOperand(self.rh[i.reg3])),
            // Flags as CMPF32 RaH,RbH, then RaH takes RbH when it is beyond it.
            // The value left in RaH has NaN as infinity, a denormal as +0.
            .maxf32, .minf32 => {
                if (self.minMaxTaken(opcode == .maxf32, self.rh[i.reg], self.rh[i.reg2])) self.rh[i.reg] = self.rh[i.reg2];
                self.rh[i.reg] = fpuResult(self.rh[i.reg]);
            },
            .maxf32_imm, .minf32_imm => {
                if (self.minMaxTaken(opcode == .maxf32_imm, self.rh[i.reg], i.imm << 16)) self.rh[i.reg] = i.imm << 16;
                self.rh[i.reg] = fpuResult(self.rh[i.reg]);
            },
            // MOV32 RcH,RdH happens only when RaH takes RbH, and reads RdH before
            // the MAXF32/MINF32 write.
            .maxf32_mov32, .minf32_mov32 => {
                const moved = self.rh[i.reg4];
                if (self.minMaxTaken(opcode == .maxf32_mov32, self.rh[i.reg], self.rh[i.reg2])) {
                    self.rh[i.reg] = self.rh[i.reg2];
                    self.rh[i.reg3] = moved;
                }
                self.rh[i.reg] = fpuResult(self.rh[i.reg]);
            },
            .cmpf32_zero => self.compareF32(fpuOperand(self.rh[i.reg]), 0),
            // Clears the whole Ra: compilers return a double 0.0 with ZERO R0.
            .zero_rah => self.setR64(i.reg, 0),
            // 16-bit results: RaH(31:16) is the sign extension (signed) or 0.
            .f32toi16, .f32toi16r => {
                const f = fpuOperand(self.rh[i.reg2]);
                const r: i16 = floatToInt(i16, if (opcode == .f32toi16) @trunc(f) else roundHalfEven(f));
                self.rh[i.reg] = @bitCast(@as(i32, r));
            },
            .f32toui16, .f32toui16r => {
                const f = fpuOperand(self.rh[i.reg2]);
                self.rh[i.reg] = floatToInt(u16, if (opcode == .f32toui16) @trunc(f) else roundHalfEven(f));
            },
            // Exact: every 16-bit integer is a float.
            .i16tof32 => self.rh[i.reg] = i16ToF32(@truncate(self.rh[i.reg2])),
            .i16tof32_rah_mem16 => self.rh[i.reg] = i16ToF32(try self.readLoc16As(class, i.loc)),
            .ui16tof32 => self.rh[i.reg] = @bitCast(@as(f32, @floatFromInt(@as(u16, @truncate(self.rh[i.reg2]))))),
            .ui16tof32_rah_mem16 => self.rh[i.reg] = @bitCast(@as(f32, @floatFromInt(try self.readLoc16As(class, i.loc)))),
            .mov16_mem16_rah => try self.store16(try self.resolveAs(class, i.loc, .w16), @truncate(self.rh[i.reg])),
            .f32toi32 => self.rh[i.reg] = @bitCast(floatToInt(i32, @trunc(fpuOperand(self.rh[i.reg2])))),
            .i32tof32 => {
                const v: i32 = @bitCast(self.rh[i.reg2]);
                self.rh[i.reg] = self.finishF32(@floatFromInt(v), @floatFromInt(v));
            },
            .i32tof32_rah_mem32 => {
                const v: i32 = @bitCast(try self.readLoc32As(class, i.loc));
                self.rh[i.reg] = self.finishF32(@floatFromInt(v), @floatFromInt(v));
            },
            .ui32tof32 => {
                const v = self.rh[i.reg2];
                self.rh[i.reg] = self.finishF32(@floatFromInt(v), @floatFromInt(v));
            },
            .eisqrtf32 => self.rh[i.reg] = self.estimate(f32, .inv_sqrt, fpuOperand(self.rh[i.reg2])),
            .einvf32 => self.rh[i.reg] = self.estimate(f32, .inverse, fpuOperand(self.rh[i.reg2])),
            .fracf32 => self.rh[i.reg] = @bitCast(fraction(fpuOperand(self.rh[i.reg2]))),
            .movd32_rah_mem32 => {
                const v = try self.readAndCopyUp32(class, i.loc, 2);
                self.rh[i.reg] = v;
                self.setFpuMoveFlags(v);
            },
            .testtf => self.stf.tf = self.fpuCondition(i.cond),
            // Swaps the whole registers (RaH and RaL with RbH and RbL).
            .swapf => if (self.fpuCondition(i.cond)) {
                const a = self.r64(i.reg);
                self.setR64(i.reg, self.r64(i.reg2));
                self.setR64(i.reg2, a);
            },
            // STF is saved before the SETFLG part changes it.
            .save => {
                self.rh_shadow = self.rh;
                self.stf_shadow = self.stf;
                self.setStfFlags(i.imm);
                self.stf.shdws = true;
            },
            .restore => {
                self.rh = self.rh_shadow;
                self.stf = self.stf_shadow;
                self.stf.shdws = false;
            },
            .zeroa => {
                self.rh = @splat(0);
                self.rl = @splat(0);
            },

            // Parallel arithmetic: both halves read their sources before either
            // writes, so the MOV32 sees RdH (store) or memory (load) unaffected
            // by the arithmetic result.
            .mpyf32_mov32_load,
            .addf32_mov32_load,
            .subf32_mov32_load,
            .mpyf32_mov32_store,
            .addf32_mov32_store,
            .subf32_mov32_store,
            => {
                const b = fpuOperand(self.rh[i.reg2]);
                const c = fpuOperand(self.rh[i.reg3]);
                const result = switch (opcode) {
                    .mpyf32_mov32_load, .mpyf32_mov32_store => self.arithF32(.mul, b, c),
                    .addf32_mov32_load, .addf32_mov32_store => self.arithF32(.add, b, c),
                    else => self.arithF32(.sub, b, c),
                };
                switch (opcode) {
                    .mpyf32_mov32_load, .addf32_mov32_load, .subf32_mov32_load => {
                        const v = try self.readLoc32As(class, i.loc);
                        self.rh[i.reg4] = v;
                        self.setFpuMoveFlags(v);
                    },
                    else => try self.write32(try self.resolveAs(class, i.loc, .w32), self.rh[i.reg4]),
                }
                self.rh[i.reg] = result;
            },
            .macf32_r3_mov32_load, .macf32_r7_mov32_load => {
                const acc: u3 = if (opcode == .macf32_r3_mov32_load) 3 else 7;
                const sum = self.arithF32(.add, fpuOperand(self.rh[acc]), fpuOperand(self.rh[acc - 1]));
                const product = self.arithF32(.mul, fpuOperand(self.rh[i.reg2]), fpuOperand(self.rh[i.reg3]));
                const v = try self.readLoc32As(class, i.loc);
                self.rh[acc] = sum;
                self.rh[i.reg] = product;
                self.rh[i.reg4] = v;
                self.setFpuMoveFlags(v);
            },
            .mpyf32_addf32, .mpyf32_subf32 => {
                const e: u3 = @truncate(i.imm);
                const f: u3 = @truncate(i.imm >> 3);
                const product = self.arithF32(.mul, fpuOperand(self.rh[i.reg2]), fpuOperand(self.rh[i.reg3]));
                const other = if (opcode == .mpyf32_addf32)
                    self.arithF32(.add, fpuOperand(self.rh[e]), fpuOperand(self.rh[f]))
                else
                    self.arithF32(.sub, fpuOperand(self.rh[e]), fpuOperand(self.rh[f]));
                self.rh[i.reg] = product;
                self.rh[i.reg4] = other;
            },

            // TMU. Results are the single-precision value of the function rounded
            // to nearest whatever RNDF32 (SPRUHS1); the hardware algorithms of the
            // transcendental functions may differ in the last bit.
            .divf32 => self.rh[i.reg] = self.divideTmu(fpuOperand(self.rh[i.reg2]), fpuOperand(self.rh[i.reg3])),
            .sqrtf32 => {
                const b = fpuOperand(self.rh[i.reg2]);
                // Negative inputs and +inf set LVF: 0 and +inf.
                self.rh[i.reg] = if (b < 0) blk: {
                    self.stf.lvf = true;
                    break :blk 0;
                } else if (std.math.isInf(b)) blk: {
                    self.stf.lvf = true;
                    break :blk 0x7F80_0000;
                } else self.finishTmu(@sqrt(b), @sqrt(@as(f64, b)));
            },
            // Products with the single-precision 2pi and 1/2pi constants.
            .mpy2pif32, .div2pif32 => {
                const k: f32 = @bitCast(@as(u32, if (opcode == .mpy2pif32) 0x40C9_0FDB else 0x3E22_F983));
                const b = fpuOperand(self.rh[i.reg2]);
                self.rh[i.reg] = self.finishTmu(b * k, @as(f64, b) * k);
            },
            .sinpuf32, .cospuf32 => {
                // Per-unit angle: 1.0 is a full turn.
                const turns: f64 = fpuOperand(self.rh[i.reg2]);
                const angle = 2.0 * std.math.pi * (turns - @trunc(turns));
                const v = if (opcode == .sinpuf32) @sin(angle) else @cos(angle);
                self.rh[i.reg] = self.finishTmu(@floatCast(v), v);
            },
            .atanpuf32 => {
                const v = std.math.atan(@as(f64, fpuOperand(self.rh[i.reg2]))) / (2.0 * std.math.pi);
                self.rh[i.reg] = self.finishTmu(@floatCast(v), v);
            },
            // TMU type 1. IEXP2F32 is 2^-|x| (the compiler's exp2f is 1 / IEXP2F32,
            // its powf takes the reciprocal for negative exponents), LOG2F32 is
            // log2(|x|) (TI's nonlinear PID takes the log of signed values).
            .iexp2f32 => {
                const b: f64 = @abs(fpuOperand(self.rh[i.reg2]));
                const v = @exp2(-b);
                self.rh[i.reg] = self.finishTmu(@floatCast(v), v);
            },
            .log2f32 => {
                const b: f64 = @abs(fpuOperand(self.rh[i.reg2]));
                // log2(0): -inf, LVF.
                if (b == 0) self.stf.lvf = true;
                const v = @log2(b);
                self.rh[i.reg] = self.finishTmu(@floatCast(v), v);
            },
            .quadf32 => {
                // RcH = Y, RdH = X. RaH gets the quadrant offset (per unit) and RbH
                // a ratio in [-1, 1] such that atan2PU(Y, X) = RaH + atanPU(RbH).
                const y = fpuOperand(self.rh[i.reg3]);
                const x = fpuOperand(self.rh[i.reg4]);
                var quadrant: f32 = 0;
                var ratio: f32 = 0;
                if (x == 0 and y == 0) {} else if (@abs(x) >= @abs(y)) {
                    ratio = y / x;
                    if (x < 0) quadrant = if (y >= 0) 0.5 else -0.5;
                } else {
                    ratio = -x / y;
                    quadrant = if (y >= 0) 0.25 else -0.25;
                }
                self.rh[i.reg] = @bitCast(quadrant);
                self.rh[i.reg2] = @bitCast(ratio);
            },

            // FPU64.
            .mov32_ral_mem32 => {
                const v = try self.readLoc32As(class, i.loc);
                if (self.fpuCondition(i.cond)) {
                    self.rl[i.reg] = v;
                    if (i.cond == 0xF) self.setLowMoveFlags(i.reg);
                }
            },
            .mov32_mem32_ral => try self.write32(try self.resolveAs(class, i.loc, .w32), self.rl[i.reg]),
            .mov32_ral_reg => self.rl[i.reg] = try self.readLoc32As(class, i.loc),
            .mov32_reg_ral => try self.store32(try self.resolveAs(class, i.loc, .w32), self.rl[i.reg]),
            // Delay-line loads of a double half: the 32-bit word is also copied
            // to the same half of the next double.
            .movdd32_rah_mem32 => {
                const v = try self.readAndCopyUp32(class, i.loc, 4);
                self.rh[i.reg] = v;
                self.setFpuMoveFlags(v);
            },
            .movdd32_ral_mem32 => {
                self.rl[i.reg] = try self.readAndCopyUp32(class, i.loc, 4);
                self.setLowMoveFlags(i.reg);
            },
            .movix_ral => self.rl[i.reg] = (self.rl[i.reg] & 0xFFFF) | i.imm << 16,
            .movxi_ral => self.rl[i.reg] = (self.rl[i.reg] & 0xFFFF_0000) | (i.imm & 0xFFFF),
            .mov32_rah_rbl => self.rh[i.reg] = self.rl[i.reg2],
            .mov32_ral_rbh => self.rl[i.reg] = self.rh[i.reg2],
            .mov64 => if (self.fpuCondition(i.cond)) {
                const v = self.r64(i.reg2);
                self.setR64(i.reg, v);
                if (i.cond == 0xF) {
                    self.setF64Flags(v);
                    self.stf.ni = v >> 63 != 0;
                    self.stf.zi = v == 0;
                }
            },
            .f32tof64 => self.convertF32ToF64(i.reg, self.rh[i.reg2]),
            .f32tof64_mem32 => self.convertF32ToF64(i.reg, try self.readLoc32As(class, i.loc)),
            .f32dtof64_mem32 => self.convertF32ToF64(i.reg, try self.readAndCopyUp32(class, i.loc, 2)),
            // F64TOF32 rounds as RNDF32 says but leaves the flags alone.
            .f64tof32 => {
                const latched = self.stf;
                const d = self.f64Operand(i.reg2);
                self.rh[i.reg] = self.finishF32(@floatCast(d), d);
                self.stf.lvf = latched.lvf;
                self.stf.luf = latched.luf;
            },
            .f64toi32 => self.rh[i.reg] = @bitCast(floatToInt(i32, @trunc(self.f64Operand(i.reg2)))),
            .f64toui32 => self.rh[i.reg] = floatToInt(u32, @trunc(self.f64Operand(i.reg2))),
            .f64toi64 => self.setR64(i.reg, @bitCast(floatToInt(i64, @trunc(self.f64Operand(i.reg2))))),
            .f64toui64 => self.setR64(i.reg, floatToInt(u64, @trunc(self.f64Operand(i.reg2)))),
            // Exact: every 32-bit integer is a double.
            .i32tof64 => self.setR64(i.reg, @bitCast(@as(f64, @floatFromInt(@as(i32, @bitCast(self.rh[i.reg2])))))),
            .i32tof64_mem32 => {
                const v: i32 = @bitCast(try self.readLoc32As(class, i.loc));
                self.setR64(i.reg, @bitCast(@as(f64, @floatFromInt(v))));
            },
            .ui32tof64 => self.setR64(i.reg, @bitCast(@as(f64, @floatFromInt(self.rh[i.reg2])))),
            .ui32tof64_mem32 => self.setR64(i.reg, @bitCast(@as(f64, @floatFromInt(try self.readLoc32As(class, i.loc))))),
            .i64tof64 => self.setR64(i.reg, self.intToF64(@as(i64, @bitCast(self.r64(i.reg2))))),
            .ui64tof64 => self.setR64(i.reg, self.intToF64(self.r64(i.reg2))),
            .fracf64 => self.setR64(i.reg, @bitCast(fraction(self.f64Operand(i.reg2)))),
            .einvf64 => self.setR64(i.reg, self.estimate(f64, .inverse, self.f64Operand(i.reg2))),
            .eisqrtf64 => self.setR64(i.reg, self.estimate(f64, .inv_sqrt, self.f64Operand(i.reg2))),
            .absf64 => {
                const v = self.r64(i.reg2) & ~sign64;
                self.setR64(i.reg, v);
                self.stf.nf = false;
                self.stf.zf = v & exponent64 == 0;
            },
            // Ra = -Rb when the condition holds, Rb otherwise.
            .negf64 => if (self.fpuCondition(i.cond)) {
                const v = self.r64(i.reg2) ^ sign64;
                self.setR64(i.reg, v);
                if (i.cond == 0xF) self.setF64Flags(v);
            } else {
                self.setR64(i.reg, self.r64(i.reg2));
            },
            .cmpf64 => self.compareF64(self.f64Operand(i.reg), self.f64Operand(i.reg2)),
            .cmpf64_imm => self.compareF64(self.f64Operand(i.reg), doubleHi(i.imm)),
            .cmpf64_zero => self.compareF64(self.f64Operand(i.reg), 0),
            // As MAXF32 / MINF32: flags as CMPF64, the value left in Ra has NaN
            // as infinity, a denormal as +0.
            .maxf64, .minf64 => {
                if (self.minMaxTaken64(opcode == .maxf64, self.r64(i.reg), self.r64(i.reg2))) self.setR64(i.reg, self.r64(i.reg2));
                self.setR64(i.reg, fpuResult64(self.r64(i.reg)));
            },
            .maxf64_imm, .minf64_imm => {
                const imm: u64 = @as(u64, i.imm) << 48;
                if (self.minMaxTaken64(opcode == .maxf64_imm, self.r64(i.reg), imm)) self.setR64(i.reg, imm);
                self.setR64(i.reg, fpuResult64(self.r64(i.reg)));
            },
            .maxf64_mov64, .minf64_mov64 => {
                const moved = self.r64(i.reg4);
                if (self.minMaxTaken64(opcode == .maxf64_mov64, self.r64(i.reg), self.r64(i.reg2))) {
                    self.setR64(i.reg, self.r64(i.reg2));
                    self.setR64(i.reg3, moved);
                }
                self.setR64(i.reg, fpuResult64(self.r64(i.reg)));
            },
            .mpyf64 => self.setR64(i.reg, self.arithF64(.mul, self.f64Operand(i.reg2), self.f64Operand(i.reg3))),
            .addf64 => self.setR64(i.reg, self.arithF64(.add, self.f64Operand(i.reg2), self.f64Operand(i.reg3))),
            .subf64 => self.setR64(i.reg, self.arithF64(.sub, self.f64Operand(i.reg2), self.f64Operand(i.reg3))),
            .mpyf64_imm => self.setR64(i.reg, self.arithF64(.mul, self.f64Operand(i.reg2), doubleHi(i.imm))),
            .addf64_imm => self.setR64(i.reg, self.arithF64(.add, self.f64Operand(i.reg2), doubleHi(i.imm))),
            .subf64_imm => self.setR64(i.reg, self.arithF64(.sub, doubleHi(i.imm), self.f64Operand(i.reg2))),
            .mpyf64_addf64, .mpyf64_subf64 => {
                const e: u3 = @truncate(i.imm);
                const f: u3 = @truncate(i.imm >> 3);
                const product = self.arithF64(.mul, self.f64Operand(i.reg2), self.f64Operand(i.reg3));
                const other = if (opcode == .mpyf64_addf64)
                    self.arithF64(.add, self.f64Operand(e), self.f64Operand(f))
                else
                    self.arithF64(.sub, self.f64Operand(e), self.f64Operand(f));
                self.setR64(i.reg, product);
                self.setR64(i.reg4, other);
            },
            // As the FPU32 parallel forms, both halves read their sources first.
            .mpyf64_mov32_load,
            .addf64_mov32_load,
            .subf64_mov32_load,
            .mpyf64_mov32_store,
            .addf64_mov32_store,
            .subf64_mov32_store,
            => {
                const move: decode_mod.ParallelMove64 = @bitCast(i.imm);
                const b = self.f64Operand(i.reg2);
                const c = self.f64Operand(i.reg3);
                const result = switch (opcode) {
                    .mpyf64_mov32_load, .mpyf64_mov32_store => self.arithF64(.mul, b, c),
                    .addf64_mov32_load, .addf64_mov32_store => self.arithF64(.add, b, c),
                    else => self.arithF64(.sub, b, c),
                };
                switch (opcode) {
                    .mpyf64_mov32_load, .addf64_mov32_load, .subf64_mov32_load => try self.loadHalf(class, i.loc, i.reg4, move.low),
                    else => try self.write32(try self.resolveAs(class, i.loc, .w32), if (move.low) self.rl[i.reg4] else self.rh[i.reg4]),
                }
                self.setR64(i.reg, result);
            },
            .macf64_mov32_load => {
                const move: decode_mod.ParallelMove64 = @bitCast(i.imm);
                const acc: u3 = if (move.r7) 7 else 3;
                const sum = self.arithF64(.add, self.f64Operand(acc), self.f64Operand(acc - 1));
                const product = self.arithF64(.mul, self.f64Operand(i.reg2), self.f64Operand(i.reg3));
                try self.loadHalf(class, i.loc, i.reg4, move.low);
                self.setR64(acc, sum);
                self.setR64(i.reg, product);
            },
            .predivf64 => self.startDivision(),
            .subc3f64 => for (0..3) |_| self.divisionStep(),
            .postdivf64 => self.setR64(1, self.finishDivision()),

            // Fast integer division (see `Op.absi32div32`).
            .absi32div32, .absi32div32u, .absi64div32, .absi64div32u, .absi64div64, .absi64div64u => {
                const wide_num = opcode != .absi32div32 and opcode != .absi32div32u;
                const wide_den = opcode == .absi64div64 or opcode == .absi64div64u;
                const unsigned_den = opcode == .absi32div32u or opcode == .absi64div32u or opcode == .absi64div64u;
                const num = self.idivNumerator(wide_num);
                const den = self.idivDenominator(wide_den);
                const num_negative = num.negative(wide_num);
                self.stf.ni = num_negative;
                self.stf.tf = num_negative != (!unsigned_den and den.negative(wide_den));
                self.setIdivNumerator(wide_num, num.magnitude(wide_num));
                if (!unsigned_den) self.setIdivDenominator(wide_den, den.magnitude(wide_den));
                self.setIdivRemainder(wide_den, 0);
            },
            .subc4ui32 => {
                var num = self.rh[1];
                var rem = self.rh[2];
                for (0..4) |_| idivStep(u32, &rem, &num, self.rh[3]);
                self.rh[1] = num;
                self.rh[2] = rem;
                self.stf.zi = rem == 0;
            },
            .subc2ui64 => {
                var num = self.idivNumerator(true).bits;
                var rem = self.idivRemainder(true).bits;
                for (0..2) |_| idivStep(u64, &rem, &num, self.idivDenominator(true).bits);
                self.setIdivNumerator(true, num);
                self.setIdivRemainder(true, rem);
                self.stf.zi = rem == 0;
            },
            .negi32div32, .enegi32div32, .mnegi32div32, .negi64div32, .enegi64div32, .mnegi64div32, .negi64div64,
            .enegi64div64, .mnegi64div64,
            => {
                const wide_quo = opcode != .negi32div32 and opcode != .enegi32div32 and opcode != .mnegi32div32;
                const wide_rem = opcode == .negi64div64 or opcode == .enegi64div64 or opcode == .mnegi64div64;
                var quo = self.idivNumerator(wide_quo).bits;
                var rem = self.idivRemainder(wide_rem).bits;
                const den = self.idivDenominator(wide_rem).bits;
                const mask: u64 = if (wide_rem) std.math.maxInt(u64) else std.math.maxInt(u32);
                const negate_rem = switch (opcode) {
                    // Truncated: remainder of the numerator's sign.
                    .negi32div32, .negi64div32, .negi64div64 => self.stf.ni,
                    // Euclidean: remainder >= 0; a negative numerator with a
                    // remainder takes the next quotient.
                    .enegi32div32, .enegi64div32, .enegi64div64 => blk: {
                        if (self.stf.ni and !self.stf.zi) {
                            quo +%= 1;
                            rem = (den -% rem) & mask;
                        }
                        break :blk false;
                    },
                    // Floored: remainder of the denominator's sign; operands of
                    // opposite signs with a remainder take the next quotient.
                    else => blk: {
                        if (self.stf.tf and !self.stf.zi) {
                            quo +%= 1;
                            rem = (den -% rem) & mask;
                        }
                        break :blk self.stf.ni != self.stf.tf;
                    },
                };
                if (self.stf.tf) quo = 0 -% quo;
                if (negate_rem) rem = (0 -% rem) & mask;
                self.setIdivNumerator(wide_quo, quo);
                self.setIdivRemainder(wide_rem, rem);
            },

            // ACC (production firmware set).
            .add_acc_loc16_shift => {
                const x = self.extend16(try self.readLoc16As(class, i.loc)) << i.shift;
                const c = self.st0.c;
                self.acc = self.addSub32(self.acc, x, 0, false);
                // With a 16-bit shift, a carry sets C but no carry leaves it unchanged.
                if (i.shift == 16) self.st0.c = self.st0.c or c;
            },
            .sub_acc_loc16_shift => {
                const x = self.extend16(try self.readLoc16As(class, i.loc)) << i.shift;
                const c = self.st0.c;
                self.acc = self.addSub32(self.acc, x, 0, true);
                // With a 16-bit shift, a borrow clears C but no borrow leaves it unchanged.
                if (i.shift == 16) self.st0.c = self.st0.c and c;
            },
            .or_acc_imm16_shift => {
                self.acc |= i.imm << i.shift;
                self.setNz32(self.acc);
            },
            .mpyb_acc_t_imm8 => {
                self.acc = @bitCast(@as(i32, @as(i16, @bitCast(self.t()))) * @as(i32, @intCast(i.imm)));
                self.setNz32(self.acc);
            },
            .mpyxu_acc_t_loc16 => {
                self.acc = @bitCast(@as(i32, @as(i16, @bitCast(self.t()))) * @as(i32, try self.readLoc16As(class, i.loc)));
                self.setNz32(self.acc);
            },
            .mpyxu_p_t_loc16 => self.p = @bitCast(@as(i32, @as(i16, @bitCast(self.t()))) * @as(i32, try self.readLoc16As(class, i.loc))),
            .mpy_p_t_loc16 => {
                const x: i16 = @bitCast(try self.readLoc16As(class, i.loc));
                self.p = @bitCast(@as(i32, @as(i16, @bitCast(self.t()))) * x);
            },
            .mpya_p_t_loc16 => {
                const x: i16 = @bitCast(try self.readLoc16As(class, i.loc));
                self.acc = self.addSub32(self.acc, self.productShifted(), 0, false);
                self.p = @bitCast(@as(i32, @as(i16, @bitCast(self.t()))) * x);
            },
            .mov_arn_loc16 => self.setAr(i.reg, try self.readLoc16As(class, i.loc)),
            .mov_loc16_ax_cond => {
                // The addressing mode is applied whether the condition holds or not.
                const op = try self.resolveAs(class, i.loc, .w16);
                if (self.condition(i.cond)) try self.store16(op, self.getAx(i.reg));
            },
            .subr_loc16_ax => {
                const op = try self.resolveAs(class, i.loc, .w16);
                try self.write16(op, self.addSub16(self.getAx(i.reg), try self.read16(op), true));
            },
            .and_acc_loc16 => {
                self.acc &= try self.readLoc16As(class, i.loc);
                self.setNz32(self.acc);
            },

            // AX (production firmware set).
            .asr_ax_imm, .asr_ax_t, .lsl_ax_t, .lsr_ax_t => {
                const v = self.getAx(i.reg);
                const s: u5 = if (opcode == .asr_ax_imm) i.shift else @truncate(self.t() & 0xF);
                var r = v;
                if (s == 0) {
                    // Shift by T with T(3:0) = 0: value unchanged, C cleared.
                    self.st0.c = false;
                } else if (opcode == .lsl_ax_t) {
                    const shifted = @as(u32, v) << s;
                    self.st0.c = shifted & 0x1_0000 != 0;
                    r = @truncate(shifted);
                } else {
                    self.st0.c = (v >> @intCast(s - 1)) & 1 != 0;
                    r = if (opcode == .lsr_ax_t)
                        @truncate(@as(u32, v) >> s)
                    else
                        @bitCast(@as(i16, @truncate(@as(i32, @as(i16, @bitCast(v))) >> s)));
                }
                self.setAx(i.reg, r);
                self.setNz16(r);
            },
            .not_ax => {
                const r = ~self.getAx(i.reg);
                self.setAx(i.reg, r);
                self.setNz16(r);
            },
            .min_ax_loc16, .max_ax_loc16 => {
                const x = try self.readLoc16As(class, i.loc);
                const v = self.getAx(i.reg);
                const a: i16 = @bitCast(v);
                const b: i16 = @bitCast(x);
                // Flags from AX - loc16.
                _ = self.addSub16(v, x, true);
                if ((opcode == .min_ax_loc16 and a > b) or (opcode == .max_ax_loc16 and a < b)) self.setAx(i.reg, x);
            },

            // loc16 (production firmware set).
            .dec_loc16 => {
                const op = try self.resolveAs(class, i.loc, .w16);
                try self.write16(op, self.addSub16(try self.read16(op), 1, true));
            },
            .cmp_loc16_imm16s => {
                const x = try self.readLoc16As(class, i.loc);
                const imm: u16 = @truncate(i.imm);
                self.compare(@as(i16, @bitCast(x)), @as(i16, @bitCast(imm)), x, imm);
            },
            .mpyu_p_t_loc16 => self.p = @as(u32, self.t()) * try self.readLoc16As(class, i.loc),

            // Status registers. ST0/ST1 are pushed as raw 16-bit words.
            .push_st0 => try self.push16(@bitCast(self.st0)),
            .push_st1 => try self.push16(@bitCast(self.st1)),
            .pop_st0 => self.st0 = @bitCast(try self.pop16()),
            .pop_st1 => {
                self.st1 = @bitCast(try self.pop16());
                self.interruptStateChanged();
            },
            .push_ar1h_ar0h => {
                const v = (self.xar[1] & 0xFFFF_0000) | self.xar[0] >> 16;
                try self.mem.write32(self.sp, v);
                self.sp +%= 2;
            },
            // RPC saved / restored as LCR / LRETR do: low word first.
            .push_rpc => {
                try self.push16(@truncate(self.rpc));
                try self.push16(@truncate(self.rpc >> 16));
            },
            .pop_rpc => {
                const high = try self.pop16();
                const low = try self.pop16();
                self.rpc = @truncate(@as(u32, high) << 16 | low);
            },
            .pop_ar1h_ar0h => {
                self.sp -%= 2;
                const v = try self.mem.read32(self.sp);
                self.xar[0] = (v << 16) | (self.xar[0] & 0xFFFF);
                self.xar[1] = (v & 0xFFFF_0000) | (self.xar[1] & 0xFFFF);
            },
            // Register pairs: the first-named register is the high word.
            .push_t_st0 => try self.push32(@as(u32, self.t()) << 16 | @as(u16, @bitCast(self.st0))),
            .pop_t_st0 => {
                const v = try self.pop32();
                self.st0 = @bitCast(@as(u16, @truncate(v)));
                self.setT(@truncate(v >> 16));
            },
            .push_dp_st1 => try self.push32(@as(u32, self.dp) << 16 | @as(u16, @bitCast(self.st1))),
            .pop_dp_st1 => {
                const v = try self.pop32();
                self.st1 = @bitCast(@as(u16, @truncate(v)));
                self.dp = @truncate(v >> 16);
                self.interruptStateChanged();
                cyc = 5;
            },
            .push_arn_arm => try self.push32(@as(u32, self.ar(i.reg + 1)) << 16 | self.ar(i.reg)),
            .pop_arn_arm => {
                const v = try self.pop32();
                self.setAr(i.reg, @truncate(v));
                self.setAr(i.reg + 1, @truncate(v >> 16));
            },
            .push_rb => try self.push32(self.rbValue()),
            .pop_rb => {
                self.setRb(try self.pop32(), next);
                if (self.rptb != null) self.interruptStateChanged();
            },

            // Interrupt registers. Cycle counts assumed (not checked on hardware):
            // 2 for the read-modify-write forms, 5 for MOV IER (pipeline protected).
            // OR IFR raises the interrupts of its bits, AND IFR cancels them.
            .mov_loc16_ier => try self.store16(try self.resolveAs(class, i.loc, .w16), self.ier),
            .mov_ier_loc16 => {
                self.ier = try self.readLoc16As(class, i.loc);
                self.interruptStateChanged();
                cyc = 5;
            },
            .push_ifr => try self.push16(self.ifr),
            .pop_ifr => {
                self.ifr = try self.pop16();
                self.interruptStateChanged();
                cyc = 5;
            },
            .push_dbgier => try self.push16(self.dbgier),
            .pop_dbgier => {
                self.dbgier = try self.pop16();
                cyc = 5;
            },
            // Debug context (DBGSTAT) not modelled: only DBGM is set.
            .aborti => {
                self.st1.dbgm = true;
                cyc = 2;
            },
            .itrap0, .itrap1 => return self.illegalInstruction(next),
            .idle => return self.executeIdle(next),
            .and_ier_imm16, .or_ier_imm16, .and_ifr_imm16, .or_ifr_imm16 => {
                const imm: u16 = @truncate(i.imm);
                switch (opcode) {
                    .and_ier_imm16 => self.ier &= imm,
                    .or_ier_imm16 => self.ier |= imm,
                    .and_ifr_imm16 => self.ifr &= imm,
                    else => self.ifr |= imm,
                }
                self.interruptStateChanged();
                cyc = 2;
            },
            // Software interrupts: taken whatever INTM and IER. INTR clears the
            // IFR and IER bits of a maskable vector as a hardware interrupt does;
            // TRAP leaves them.
            .intr, .trap => {
                const vector: u5 = @intCast(i.imm);
                const maskable = opcode == .intr and vector >= 1 and vector <= 16;
                if (maskable) self.ifr &= ~(@as(u16, 1) << @intCast(vector - 1));
                new_pc = try self.enterInterrupt(vector, next, maskable);
                cyc = software_interrupt_cycles;
            },
            .iret => {
                new_pc = @truncate(try self.pop32());
                self.ier = @truncate(try self.pop32());
                const dp_st1 = try self.pop32();
                self.dp = @truncate(dp_st1 >> 16);
                // LOOP, IDLESTAT and M0M1MAP keep their current value.
                const kept: u16 = @bitCast(St1{ .intm = false, .dbgm = false, .vmap = false, .loop = true, .idlestat = true, .m0m1map = true });
                self.st1 = @bitCast((@as(u16, @truncate(dp_st1)) & ~kept) | (@as(u16, @bitCast(self.st1)) & kept));
                const ar1_ar0 = try self.pop32();
                self.setAr(0, @truncate(ar1_ar0));
                self.setAr(1, @truncate(ar1_ar0 >> 16));
                self.p = try self.pop32();
                self.acc = try self.pop32();
                const t_st0 = try self.pop32();
                self.st0 = @bitCast(@as(u16, @truncate(t_st0)));
                self.setT(@truncate(t_st0 >> 16));
                self.sp -%= 1;
                // RA = RAS, RAS = 0.
                const rb = self.rbValue();
                self.setRb(rb & ~(rb_ras | rb_ra) | (if (rb & rb_ras != 0) rb_ra else 0), new_pc);
                if (self.int_depth != 0) {
                    self.int_depth -= 1;
                    if (self.trace) |bus| bus.publish(self.int_depth_signal, self.int_depth);
                }
                self.interruptStateChanged();
                cyc = software_interrupt_cycles;
            },

            // Program flow (production firmware set).
            .ffc_imm22 => {
                self.xar[7] = next;
                new_pc = @truncate(i.imm);
                cyc = 4;
            },
            .lb_xar7 => {
                new_pc = @truncate(self.xar[7] & 0x3F_FFFF);
                cyc = 4;
            },

            // FPU status moves.
            .mov32_mem32_stf => try self.write32(try self.resolveAs(class, i.loc, .w32), @bitCast(self.stf)),
            .mov32_stf_mem32 => self.stf = @bitCast(try self.readLoc32As(class, i.loc)),

            // CRC unit (VCRC).
            .vcrcclr => self.vcrc = 0,
            .vcrc8l_1, .vcrc8h_1, .vcrc16p1l_1, .vcrc16p1h_1, .vcrc16p2l_1, .vcrc16p2h_1, .vcrc24l_1, .vcrc24h_1, .vcrc32l_1, .vcrc32h_1, .vcrc32p2l_1, .vcrc32p2h_1 => {
                const crc: FixedCrc = switch (opcode) {
                    .vcrc8l_1, .vcrc8h_1 => .{ .poly = 0x07, .width = 8 },
                    .vcrc16p1l_1, .vcrc16p1h_1 => .{ .poly = 0x8005, .width = 16 },
                    .vcrc16p2l_1, .vcrc16p2h_1 => .{ .poly = 0x1021, .width = 16 },
                    .vcrc24l_1, .vcrc24h_1 => .{ .poly = 0x5D_6DCB, .width = 24 },
                    .vcrc32l_1, .vcrc32h_1 => .{ .poly = 0x04C1_1DB7, .width = 32 },
                    else => .{ .poly = 0x1EDC_6F41, .width = 32 },
                };
                const high = switch (opcode) {
                    .vcrc8h_1, .vcrc16p1h_1, .vcrc16p2h_1, .vcrc24h_1, .vcrc32h_1, .vcrc32p2h_1 => true,
                    else => false,
                };
                const v = try self.readLoc16As(class, i.loc);
                var byte: u8 = @truncate(if (high) v >> 8 else v);
                if (self.crcmsgflip) byte = @bitReverse(byte);
                self.vcrc = crcMsbFirst(self.vcrc, crc.poly, crc.width, byte, 8);
            },
            .vcrcl, .vcrch => {
                const v = try self.readLoc16As(class, i.loc);
                const data_bits: u4 = @as(u4, @as(u3, @truncate(self.vcrcsize))) + 1;
                const poly_bits: u6 = @as(u6, @as(u5, @truncate(self.vcrcsize >> 16))) + 1;
                const field = (if (opcode == .vcrch) v >> 8 else v) & ((@as(u16, 1) << data_bits) - 1);
                // SPRUHS1 reverses the data field when CRCMSGFLIP is set, as for
                // the fixed polynomials, but TI's configurable-polynomial library
                // and its example (C2000Ware vcrc_configpoly) show the opposite
                // bit order: CRCMSGFLIP = 1 gives the CRC of the field most
                // significant bit first (compared with table-driven MSB-first
                // CRCs), CRCMSGFLIP = 0 least significant bit first (bit-reversed
                // result compared with reflected CRCs).
                const msb_first = if (self.crcmsgflip) field else @bitReverse(field) >> @intCast(16 - @as(u5, data_bits));
                self.vcrc = crcMsbFirst(self.vcrc, self.vcrcpoly, poly_bits, msb_first, data_bits);
            },
            .vswapcrc => self.vcrc = (self.vcrc & 0xFFFF_0000) | @byteSwap(@as(u16, @truncate(self.vcrc))),
            .vmov32_vcrc_mem32 => self.vcrc = try self.readLoc32As(class, i.loc),
            .vmov32_mem32_vcrc => try self.write32(try self.resolveAs(class, i.loc, .w32), self.vcrc),
            .vmov32_vcrcpoly_mem32 => self.vcrcpoly = try self.readLoc32As(class, i.loc),
            .vmov32_mem32_vcrcpoly => try self.write32(try self.resolveAs(class, i.loc, .w32), self.vcrcpoly),
            .vmov32_vcrcsize_mem32 => self.vcrcsize = try self.readLoc32As(class, i.loc) & vcrcsize_mask,
            .vmov32_mem32_vcrcsize => try self.write32(try self.resolveAs(class, i.loc, .w32), self.vcrcsize),
            .vmov32_vstatus_mem32 => self.crcmsgflip = try self.readLoc32As(class, i.loc) & vstatus_crcmsgflip != 0,
            .vmov32_mem32_vstatus => try self.write32(try self.resolveAs(class, i.loc, .w32), if (self.crcmsgflip) vstatus_crcmsgflip else 0),
            .vmov16_vcrcdsize_mem16 => self.vcrcsize = (self.vcrcsize & ~@as(u32, 0x7)) | (try self.readLoc16As(class, i.loc) & 0x7),
            .vmov16_vcrcpsize_mem16 => self.vcrcsize = (self.vcrcsize & ~@as(u32, 0x1F_0000)) | @as(u32, try self.readLoc16As(class, i.loc) & 0x1F) << 16,
            .vmovzi_vcrcpoly => self.vcrcpoly = i.imm,
            .vmovix_vcrcpoly => self.vcrcpoly = (self.vcrcpoly & 0xFFFF) | i.imm << 16,
            .vsetcrcsize => self.vcrcsize = (i.imm >> 8 & 0x7) | (i.imm & 0x1F) << 16,
            .vsetcrcmsgflip => self.crcmsgflip = true,
            .vclrcrcmsgflip => self.crcmsgflip = false,

            // ACC (C28x core forms).
            .and_acc_imm16_shift, .xor_acc_imm16_shift => {
                const x = i.imm << i.shift;
                self.acc = if (opcode == .and_acc_imm16_shift) self.acc & x else self.acc ^ x;
                self.setNz32(self.acc);
            },
            .add_acc_loc16_t, .sub_acc_loc16_t, .mov_acc_loc16_t => {
                const x = self.extend16(try self.readLoc16As(class, i.loc)) << @as(u5, @truncate(self.t() & 0xF));
                if (opcode == .mov_acc_loc16_t) {
                    self.acc = x;
                    self.setNz32(x);
                } else {
                    self.acc = self.addSub32(self.acc, x, 0, opcode == .sub_acc_loc16_t);
                }
            },
            .addl_acc_p_pm, .subl_acc_p_pm => self.acc = self.addSub32(self.acc, self.productShifted(), 0, opcode == .subl_acc_p_pm),
            .movl_acc_p_pm => {
                self.acc = self.productShifted();
                self.setNz32(self.acc);
            },
            .cmpl_acc_p_pm => {
                const v = self.productShifted();
                self.compare(@as(i32, @bitCast(self.acc)), @as(i32, @bitCast(v)), self.acc, v);
            },
            .addul_acc_loc32, .subul_acc_loc32 => self.acc = self.addSubUnsigned32(self.acc, try self.readLoc32As(class, i.loc), opcode == .subul_acc_loc32),
            .subrl_loc32_acc => {
                const op = try self.resolveAs(class, i.loc, .w32);
                try self.write32(op, self.addSub32(self.acc, try self.read32(op), 0, true));
            },
            // Flags as CMPL, V set when ACC takes loc32.
            .maxl_acc_loc32, .minl_acc_loc32 => {
                const x = try self.readLoc32As(class, i.loc);
                const a: i32 = @bitCast(self.acc);
                const b: i32 = @bitCast(x);
                self.compare(a, b, self.acc, x);
                if (if (opcode == .maxl_acc_loc32) a < b else a > b) {
                    self.st0.v = true;
                    self.acc = x;
                }
            },
            .lsl_acc_t => {
                const s: u5 = @truncate(self.t() & 0xF);
                self.st0.c = s != 0 and (self.acc << (s -% 1)) & 0x8000_0000 != 0;
                self.acc <<= s;
                self.setNz32(self.acc);
            },
            .sfr_acc_t => {
                const s: u5 = @truncate(self.t() & 0xF);
                self.st0.c = s != 0 and (self.acc >> (s -% 1)) & 1 != 0;
                self.acc = if (self.st0.sxm) @bitCast(@as(i32, @bitCast(self.acc)) >> s) else self.acc >> s;
                self.setNz32(self.acc);
            },
            // As NORM ACC,XARn++/--, on the XARn selected by ARP.
            .norm_acc_arp => {
                const top = self.acc >> 30;
                if (self.acc != 0 and (top == 0 or top == 3)) {
                    self.acc <<= 1;
                    self.st0.tc = false;
                    const n = self.st1.arp;
                    switch (@as(decode_mod.NormStep, @fromBackingInt(@as(u3, @intCast(i.imm))))) {
                        .none => {},
                        .inc => self.xar[n] +%= 1,
                        .dec => self.xar[n] -%= 1,
                        .inc_ar0 => self.xar[n] +%= self.ar(0),
                        .dec_ar0 => self.xar[n] -%= self.ar(0),
                    }
                } else {
                    self.st0.tc = true;
                }
                self.setNz32(self.acc);
                cyc = 4;
            },

            // AX, auxiliary registers (C28x core forms).
            .sxtb_ax => {
                const r: u16 = @bitCast(@as(i16, @as(i8, @bitCast(@as(u8, @truncate(self.getAx(i.reg)))))));
                self.setAx(i.reg, r);
                self.setNz16(r);
            },
            .flip_ax => {
                const r = @bitReverse(self.getAx(i.reg));
                self.setAx(i.reg, r);
                self.setNz16(r);
            },
            .mov_xarn_pc => self.xar[i.reg] = self.pc,
            // AR[ARP] compared with AR0, unsigned: 0 equal, 1 below, 2 above, 3 different.
            .cmpr => {
                const ar0 = self.ar(0);
                const other = self.ar(self.st1.arp);
                self.st0.tc = switch (i.imm) {
                    0 => other == ar0,
                    1 => other < ar0,
                    2 => other > ar0,
                    else => other != ar0,
                };
            },

            // loc16 (C28x core forms).
            // T(3:0) = 0 tests bit 15, 15 tests bit 0.
            .tbit_loc16_t => {
                const v = try self.readLoc16As(class, i.loc);
                const bit: u4 = 15 - @as(u4, @truncate(self.t()));
                self.st0.tc = (v >> bit) & 1 != 0;
            },
            .tset_loc16_bit, .tclr_loc16_bit => {
                const op = try self.resolveAs(class, i.loc, .w16);
                const v = try self.read16(op);
                const mask = @as(u16, 1) << @intCast(i.imm);
                self.st0.tc = v & mask != 0;
                try self.store16(op, if (opcode == .tset_loc16_bit) v | mask else v & ~mask);
            },
            .movb_loc16_ax_msb => try self.writeByteLoc16(i.loc, @truncate(self.getAx(i.reg) >> 8)),
            .movh_loc16_acc_shift => try self.store16(try self.resolveAs(class, i.loc, .w16), @truncate((self.acc << i.shift) >> 16)),
            // OVC in bits 15:10 (MOV) or 5:0 (MOVU), other bits zero.
            .mov_loc16_ovc => try self.store16(try self.resolveAs(class, i.loc, .w16), @as(u16, @as(u6, @bitCast(self.st0.ovc))) << 10),
            .movu_loc16_ovc => try self.store16(try self.resolveAs(class, i.loc, .w16), @as(u6, @bitCast(self.st0.ovc))),
            .movu_ovc_loc16 => self.st0.ovc = @bitCast(@as(u6, @truncate(try self.readLoc16As(class, i.loc)))),

            // P, XT (C28x core forms).
            .movx_tl_loc16 => self.xt = @bitCast(@as(i32, @as(i16, @bitCast(try self.readLoc16As(class, i.loc))))),
            .mov_tl_zero => self.xt &= 0xFFFF_0000,
            .mov_pm_ax => self.st0.pm = @truncate(self.getAx(i.reg)),
            // 64-bit maximum/minimum, low halves: N and Z come from MAXL/MINL on
            // the high halves.
            .maxcul_p_loc32, .mincul_p_loc32 => {
                const x = try self.readLoc32As(class, i.loc);
                const is_max = opcode == .maxcul_p_loc32;
                const s = self.st0;
                if (!s.z and s.n == is_max) {
                    self.p = x;
                } else if (s.z and !s.n and (if (is_max) self.p < x else self.p > x)) {
                    self.st0.v = true;
                    self.p = x;
                }
            },

            // Multiplications (C28x core forms). The accumulating forms add or
            // subtract the previous P before it is overwritten.
            .qmpyl_p_xt_loc32, .qmpyl_acc_xt_loc32, .qmpyal_p_xt_loc32, .qmpysl_p_xt_loc32, .qmpyxul_p_xt_loc32 => {
                const x = try self.readLoc32As(class, i.loc);
                const xt: i64 = @as(i32, @bitCast(self.xt));
                const product = if (opcode == .qmpyxul_p_xt_loc32) xt * @as(i64, x) else xt * @as(i32, @bitCast(x));
                const high: u32 = @truncate(@as(u64, @bitCast(product)) >> 32);
                switch (opcode) {
                    .qmpyl_acc_xt_loc32 => {
                        self.acc = high;
                        self.setNz32(high);
                        cyc = 2;
                    },
                    .qmpyal_p_xt_loc32, .qmpysl_p_xt_loc32 => {
                        self.acc = self.addSub32(self.acc, self.productShifted(), 0, opcode == .qmpysl_p_xt_loc32);
                        self.p = high;
                    },
                    else => self.p = high,
                }
            },
            // ACC +/- P unsigned, PM ignored; OVC counts carries and borrows.
            .impyal_p_xt_loc32, .impysl_p_xt_loc32 => {
                const x: i32 = @bitCast(try self.readLoc32As(class, i.loc));
                self.acc = self.addSubUnsigned32(self.acc, self.p, opcode == .impysl_p_xt_loc32);
                self.p = self.productBits(@as(i64, @as(i32, @bitCast(self.xt))) * x);
            },
            // MPY P,loc16,#16bit leaves T unchanged; the other two load it.
            .mpy_acc_loc16_imm16, .mpy_p_loc16_imm16, .mpya_p_loc16_imm16 => {
                const v = try self.readLoc16As(class, i.loc);
                const product: u32 = @bitCast(@as(i32, @as(i16, @bitCast(v))) * @as(i16, @bitCast(@as(u16, @truncate(i.imm)))));
                switch (opcode) {
                    .mpy_acc_loc16_imm16 => {
                        self.setT(v);
                        self.acc = product;
                        self.setNz32(product);
                    },
                    .mpy_p_loc16_imm16 => self.p = product,
                    else => {
                        self.acc = self.addSub32(self.acc, self.productShifted(), 0, false);
                        self.setT(v);
                        self.p = product;
                    },
                }
            },
            .sqra_loc16, .sqrs_loc16 => {
                const v = try self.readLoc16As(class, i.loc);
                self.acc = self.addSub32(self.acc, self.productShifted(), 0, opcode == .sqrs_loc16);
                self.setT(v);
                const sv: i32 = @as(i16, @bitCast(v));
                self.p = @bitCast(sv * sv);
            },

            // Program flow and emulation (C28x core forms).
            // LC/LRET save the return address on the stack, low word first;
            // RPC is left untouched.
            .lc_imm22, .lc_xar7 => {
                try self.push16(@truncate(next));
                try self.push16(@truncate(next >> 16));
                new_pc = if (opcode == .lc_imm22) @truncate(i.imm) else @truncate(self.xar[7]);
                cyc = 4;
            },
            .lret, .lrete => {
                const high = try self.pop16();
                const low = try self.pop16();
                new_pc = @truncate(@as(u32, high) << 16 | low);
                if (opcode == .lrete) {
                    self.st1.intm = false;
                    self.interruptStateChanged();
                }
                cyc = 8;
            },
            .bar => {
                const equal = self.ar(i.reg) == self.ar(i.reg2);
                const taken = if (i.cond == 0x1) equal else !equal;
                if (taken) new_pc = self.relative(@as(i16, @bitCast(@as(u16, @truncate(i.imm)))));
                cyc = if (taken) 4 else 2;
            },
            // The acknowledge value goes to the data bus, which no emulated
            // peripheral captures.
            .iack_imm16 => {},
            // Halts as ESTOP0 when a debugger is attached.
            .estop1 => event = .software_breakpoint,
            .reset => {
                self.resetCore();
                new_pc = self.entry;
            },

            // C2xLP-era multiply-accumulate. A repeated `0:pma` / `*(pma)` / `*AL`
            // operand walks program memory through a shadow address, the
            // instruction word itself being unchanged.
            .mac_p_loc16_pma, .mac_p_loc16_xar7, .xmac_loc16_pma, .xmacd_loc16_pma => {
                const prog: Address = switch (opcode) {
                    .mac_p_loc16_pma => @as(u16, @truncate(i.imm +% self.rpt_index)),
                    .mac_p_loc16_xar7 => @truncate(self.xar[7]),
                    else => highProgram(i.imm +% self.rpt_index),
                };
                const op = try self.resolveAs(class, i.loc, .w16);
                if (opcode == .xmacd_loc16_pma and op != .mem) return self.illegalInstruction(next);
                const v = try self.read16(op);
                const coef: i16 = @bitCast(try self.mem.read16(prog));
                if (opcode == .mac_p_loc16_xar7) self.stepXar7(i, 1);
                self.acc = self.addSub32(self.acc, self.productShifted(), 0, false);
                self.setT(v);
                self.p = @bitCast(@as(i32, @as(i16, @bitCast(v))) * coef);
                // XMACD: [loc16 + 1] = T, the delay-line move of a FIR filter.
                if (opcode == .xmacd_loc16_pma) try self.mem.write16(op.mem +% 1, v);
                cyc = 2;
            },
            // Two 16 x 16 products: high words into ACC (flags), low words into P.
            .dmac_loc32_xar7 => {
                const prog: Address = @truncate(self.xar[7]);
                const x = try self.readLoc32As(class, i.loc);
                const y = try self.mem.read32(prog);
                self.stepXar7(i, 2);
                self.xt = x;
                const high: u32 = @bitCast(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(x >> 16))))) * @as(i16, @bitCast(@as(u16, @truncate(y >> 16)))));
                const low: u32 = @bitCast(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(x))))) * @as(i16, @bitCast(@as(u16, @truncate(y)))));
                self.acc = self.addSub32(self.acc, self.pmShifted(high), 0, false);
                self.p +%= self.pmShifted(low);
                cyc = 2;
            },
            // 32 x 32 products: QMACL keeps the high half and accumulates P << PM,
            // IMACL keeps the low bits selected by PM and accumulates P unsigned.
            .qmacl_loc32_xar7, .imacl_loc32_xar7 => {
                const prog: Address = @truncate(self.xar[7]);
                const x: i32 = @bitCast(try self.readLoc32As(class, i.loc));
                const y: i32 = @bitCast(try self.mem.read32(prog));
                self.stepXar7(i, 2);
                const product = @as(i64, x) * y;
                if (opcode == .qmacl_loc32_xar7) {
                    self.acc = self.addSub32(self.acc, self.productShifted(), 0, false);
                    self.p = @truncate(@as(u64, @bitCast(product)) >> 32);
                } else {
                    self.acc = self.addSubUnsigned32(self.acc, self.p, false);
                    self.p = self.productBits(product);
                }
                cyc = 2;
            },
            .mova_t_loc16, .movs_t_loc16 => {
                const v = try self.readLoc16As(class, i.loc);
                self.acc = self.addSub32(self.acc, self.productShifted(), 0, opcode == .movs_t_loc16);
                self.setT(v);
            },
            .mpys_p_t_loc16 => {
                const x: i16 = @bitCast(try self.readLoc16As(class, i.loc));
                self.acc = self.addSub32(self.acc, self.productShifted(), 0, true);
                self.p = @bitCast(@as(i32, @as(i16, @bitCast(self.t()))) * x);
            },
            // Delay-line moves: [loc + size] = [loc].
            .dmov_loc16, .movad_t_loc16 => {
                const addr = try self.dataMoveOperand(class, i.loc, .w16) orelse return self.illegalInstruction(next);
                const v = try self.mem.read16(addr);
                try self.mem.write16(addr +% 1, v);
                if (opcode == .movad_t_loc16) {
                    self.setT(v);
                    self.acc = self.addSub32(self.acc, self.productShifted(), 0, false);
                }
            },
            .movdl_xt_loc32 => {
                const addr = try self.dataMoveOperand(class, i.loc, .w32) orelse return self.illegalInstruction(next);
                self.xt = try self.mem.read32(addr);
                try self.mem.write32(addr +% 2, self.xt);
            },
            .zalr_acc_loc16 => {
                self.acc = @as(u32, try self.readLoc16As(class, i.loc)) << 16 | 0x8000;
                self.setNz32(self.acc);
            },
            .sbbu_acc_loc16 => self.acc = self.addSub32(self.acc, try self.readLoc16As(class, i.loc), @intFromBool(!self.st0.c), true),
            .adrk_imm8 => self.xar[self.st1.arp] +%= i.imm,
            .sbrk_imm8 => self.xar[self.st1.arp] -%= i.imm,

            // Program and I/O space moves.
            .xpread_loc16_pma, .xpread_loc16_al => {
                const low = if (opcode == .xpread_loc16_pma) i.imm else self.al();
                const v = try self.mem.read16(highProgram(low +% self.rpt_index));
                try self.store16(try self.resolveAs(class, i.loc, .w16), v);
                cyc = if (opcode == .xpread_loc16_pma) 2 else 4;
            },
            .xpwrite_al_loc16 => {
                const v = try self.readLoc16As(class, i.loc);
                try self.mem.write16(highProgram(@as(u32, self.al()) +% self.rpt_index), v);
                cyc = 4;
            },
            .in_loc16_pa, .out_pa_loc16, .uout_pa_loc16 => return error.IoSpaceUnavailable,

            // LOOPZ/LOOPNZ: one test per execution, the instruction branching to
            // itself while the loop goes on, so that interrupts are taken between
            // tests (interrupt entry clears ST1.LOOP).
            .loopz_loc16_imm16, .loopnz_loc16_imm16 => {
                const v = try self.readLoc16As(class, i.loc) & @as(u16, @truncate(i.imm));
                self.setNz16(v);
                const looping = (v == 0) == (opcode == .loopz_loc16_imm16);
                self.st1.loop = looping;
                if (looping) new_pc = self.pc;
                cyc = 5;
            },

            // C2xLP-compatible flow: targets and return addresses in the high
            // 64K of program space, 16-bit return address on the stack.
            .xb_al => {
                new_pc = highProgram(self.al());
                cyc = 7;
            },
            .xb_pma_arpn => {
                new_pc = highProgram(i.imm);
                self.st1.arp = i.reg;
                cyc = 4;
            },
            // SPRU430 also forces PC(21:16) to 0x3F when the condition is false;
            // not modelled: execution goes on after the instruction.
            .xb_pma_cond => {
                const taken = self.condition(i.cond);
                if (taken) new_pc = highProgram(i.imm);
                cyc = if (taken) 7 else 4;
            },
            .xcall_al => {
                try self.push16(@truncate(next));
                new_pc = highProgram(self.al());
                cyc = 7;
            },
            .xcall_pma_arpn => {
                try self.push16(@truncate(next));
                new_pc = highProgram(i.imm);
                self.st1.arp = i.reg;
                cyc = 4;
            },
            .xcall_pma_cond => {
                const taken = self.condition(i.cond);
                if (taken) {
                    try self.push16(@truncate(next));
                    new_pc = highProgram(i.imm);
                }
                cyc = if (taken) 7 else 4;
            },
            .xretc_cond => {
                const taken = self.condition(i.cond);
                if (taken) new_pc = highProgram(try self.pop16());
                cyc = if (taken) 7 else 4;
            },
            // Branch on AR[ARP] != 0, then the indirect-mode update of XAR[ARP],
            // then the ARP change.
            .xbanz, .xbanz_arpn => {
                const n = self.st1.arp;
                const taken = self.ar(n) != 0;
                if (taken) new_pc = highProgram(i.imm);
                switch (@as(decode_mod.NormStep, @fromBackingInt(@as(u3, @intCast(i.shift))))) {
                    .none => {},
                    .inc => self.xar[n] +%= 1,
                    .dec => self.xar[n] -%= 1,
                    .inc_ar0 => self.xar[n] +%= self.ar(0),
                    .dec_ar0 => self.xar[n] -%= self.ar(0),
                }
                if (opcode == .xbanz_arpn) self.st1.arp = i.reg;
                cyc = if (taken) 4 else 2;
            },

            // MACF32 R7H,R3H,mem32,*XAR7++: the accumulator pair alternates at
            // each repetition (RbH/R(b-1)H first, then RaH/R(a-1)H).
            .macf32_mem32_xar7 => {
                const acc_reg = if (self.rpt_index & 1 == 0) i.reg2 else i.reg;
                const tmp_reg = acc_reg -% 1;
                const x = try self.readLoc32As(class, i.loc);
                const y = try self.mem.read32(@truncate(self.xar[7]));
                self.xar[7] +%= 2;
                const sum = self.arithF32(.add, fpuOperand(self.rh[acc_reg]), fpuOperand(self.rh[tmp_reg]));
                self.rh[tmp_reg] = self.arithF32(.mul, fpuOperand(x), fpuOperand(y));
                self.rh[acc_reg] = sum;
            },
        }

        return .{ .pc = new_pc, .cycles = @intCast(cyc), .event = event };
    }

    /// Polynomial of a fixed-polynomial CRC instruction.
    const FixedCrc = struct { poly: u32, width: u6 };
    /// Writable bits of VCRCSIZE (DSIZE, PSIZE).
    const vcrcsize_mask: u32 = 0x001F_0007;
    const vstatus_crcmsgflip: u32 = 1 << 31;

    /// Non-reflected CRC update with a `width`-bit polynomial (implicit top bit,
    /// right-justified in `poly`) over the `bits` low bits of `data`, most
    /// significant first. The result is right-justified, upper bits cleared.
    fn crcMsbFirst(crc: u32, poly: u32, width: u6, data: u16, bits: u4) u32 {
        const top: u32 = @as(u32, 1) << @intCast(width - 1);
        const mask: u32 = top | (top - 1);
        var r = crc & mask;
        var k: u4 = bits;
        while (k > 0) {
            k -= 1;
            const feedback = (r & top != 0) != (data >> k & 1 != 0);
            r = (r << 1) & mask;
            if (feedback) r ^= poly & mask;
        }
        return r;
    }

    fn relative(self: *const Cpu, offset: i32) Address {
        return @truncate(@as(u32, self.pc) +% @as(u32, @bitCast(offset)));
    }

    // FPU helpers.

    fn fpuCondition(self: *const Cpu, cond: u4) bool {
        const f = self.stf;
        return switch (cond) {
            0x0 => !f.zf, // NEQ
            0x1 => f.zf, // EQ
            0x2 => !f.zf and !f.nf, // GT
            0x3 => !f.nf, // GEQ
            0x4 => f.nf, // LT
            0x5 => f.zf or f.nf, // LEQ
            0xA => f.tf, // TF
            0xB => !f.tf, // NTF
            0xC => f.luf, // LU
            0xD => f.lvf, // LV
            0xE, 0xF => true, // UNC, UNCF
            else => false,
        };
    }

    /// Flags set by moves into RaH with UNCF: NF/ZF from the float view (zero
    /// exponent counts as zero), NI/ZI from the integer view.
    pub fn setFpuMoveFlags(self: *Cpu, v: u32) void {
        const zero_exp = v & 0x7F80_0000 == 0;
        self.stf.zf = zero_exp;
        self.stf.nf = !zero_exp and v & 0x8000_0000 != 0;
        self.stf.ni = v & 0x8000_0000 != 0;
        self.stf.zi = v == 0;
    }

    /// FPU64 register Ra = RaH:RaL.
    fn r64(self: *const Cpu, n: u3) u64 {
        return @as(u64, self.rh[n]) << 32 | self.rl[n];
    }

    fn setR64(self: *Cpu, n: u3, v: u64) void {
        self.rh[n] = @truncate(v >> 32);
        self.rl[n] = @truncate(v);
    }

    /// EINVF32 / EINVF64 (1/x) and EISQRTF32 / EISQRTF64 (1/sqrt(x)): seeds for
    /// Newton-Raphson iterations. The hardware lookup is not documented: the
    /// exact value is truncated to 8 mantissa bits, so results after refinement
    /// may differ from the device in the last bits. 0 gives infinity (LVF),
    /// +inf for the square root, results too small for a normal value +0
    /// (LUF), negative square-root inputs a quiet NaN.
    fn estimate(self: *Cpu, comptime F: type, comptime function: enum { inverse, inv_sqrt }, x: F) @Int(.unsigned, @bitSizeOf(F)) {
        const Bits = @Int(.unsigned, @bitSizeOf(F));
        const mantissa_bits = std.math.floatMantissaBits(F);
        const sign_bit: Bits = 1 << (@bitSizeOf(F) - 1);
        const exponent_mask: Bits = ((1 << std.math.floatExponentBits(F)) - 1) << mantissa_bits;
        // Sign, exponent and the 8 upper mantissa bits.
        const kept: Bits = ~@as(Bits, (1 << (mantissa_bits - 8)) - 1);
        const x_bits: Bits = @bitCast(x);
        if (x == 0) {
            self.stf.lvf = true;
            return exponent_mask | if (function == .inverse) x_bits & sign_bit else 0;
        }
        if (function == .inv_sqrt and x < 0) return exponent_mask | 1 << (mantissa_bits - 1);
        const wide: f64 = x;
        const exact: F = @floatCast(if (function == .inverse) 1.0 / wide else 1.0 / @sqrt(wide));
        const bits = @as(Bits, @bitCast(exact)) & kept;
        if (bits & exponent_mask == 0) {
            if (!std.math.isInf(x)) self.stf.luf = true;
            return 0;
        }
        return bits;
    }

    /// SETFLG: `imm` is the mask of the STF bits to change (high half) and
    /// their values (low half).
    fn setStfFlags(self: *Cpu, imm: u32) void {
        const mask: u32 = imm >> 16;
        const value: u32 = imm & 0xFFFF;
        const stf: u32 = @bitCast(self.stf);
        self.stf = @bitCast((stf & ~mask) | (value & mask));
    }

    /// 32-bit load of the MOVD32 / MOVDD32 / F32DTOF64 delay-line moves: the
    /// word read is also written `distance` words further up. Register
    /// operands are only read.
    inline fn readAndCopyUp32(self: *Cpu, comptime class: LocClass, loc: u8, distance: u3) Error!u32 {
        const op = try self.resolveAs(class, loc, .w32);
        const v = try self.read32(op);
        if (op == .mem) try self.mem.write32(op.mem +% distance, v);
        return v;
    }

    /// MOV32 RaH or RaL,mem32 half of the FPU64 parallel forms, with the
    /// flags of the plain move.
    inline fn loadHalf(self: *Cpu, comptime class: LocClass, loc: u8, n: u3, low: bool) Error!void {
        const v = try self.readLoc32As(class, loc);
        if (low) {
            self.rl[n] = v;
            self.setLowMoveFlags(n);
        } else {
            self.rh[n] = v;
            self.setFpuMoveFlags(v);
        }
    }

    /// NF / ZF of the FPU64 moves, negations and conversions, from the double
    /// in `v`: a zero exponent counts as zero.
    fn setF64Flags(self: *Cpu, v: u64) void {
        const zero_exp = v & exponent64 == 0;
        self.stf.zf = zero_exp;
        self.stf.nf = !zero_exp and v & sign64 != 0;
    }

    /// Flags of the loads into RaL (MOV32 RaL,mem32 with UNCF, MOVDD32
    /// RaL,mem32), as SPRUHS1 gives them: NF / ZF from the double Ra, ZI
    /// cleared when RaL is not 0, NI unchanged.
    fn setLowMoveFlags(self: *Cpu, n: u3) void {
        self.setF64Flags(self.r64(n));
        if (self.rl[n] != 0) self.stf.zi = false;
    }

    /// Ra as an FPU64 operand.
    fn f64Operand(self: *const Cpu, n: u3) f64 {
        return fpuOperand64(self.r64(n));
    }

    /// F32TOF64 / F32DTOF64: exact, flags as the FPU64 moves.
    fn convertF32ToF64(self: *Cpu, n: u3, bits: u32) void {
        const v: u64 = @bitCast(@as(f64, fpuOperand(bits)));
        self.setR64(n, v);
        self.setF64Flags(v);
    }

    /// I64TOF64 / UI64TOF64, rounded as RNDF64 says (as I32TOF32 follows
    /// RNDF32).
    fn intToF64(self: *const Cpu, v: anytype) u64 {
        var f: f64 = @floatFromInt(v);
        if (!self.stf.rndf64) {
            const back: i128 = @intFromFloat(f);
            if (@abs(back) > @abs(@as(i128, v))) f = std.math.nextAfter(f64, f, 0);
        }
        return @bitCast(f);
    }

    /// CMPF64 flags, operands as `fpuOperand64` gives them.
    fn compareF64(self: *Cpu, a: f64, b: f64) void {
        self.stf.zf = a == b;
        self.stf.nf = a < b;
    }

    /// `minMaxTaken` for MAXF64 / MINF64.
    fn minMaxTaken64(self: *Cpu, is_max: bool, a_bits: u64, b_bits: u64) bool {
        const a = fpuOperand64(a_bits);
        const b = fpuOperand64(b_bits);
        self.compareF64(a, b);
        return if (is_max) a < b else a > b;
    }

    /// MPYF64 / ADDF64 / SUBF64 result, with the number handling of
    /// `finishF32`: rounded to nearest even (RNDF64 = 1) or toward zero
    /// (RNDF64 = 0), overflow to infinity (LVF), results too small for a
    /// normal double flushed to +0 (LUF), invalid operations giving +inf.
    /// Rounding toward zero needs the sign of the rounding error, given exactly
    /// by the error-free transforms of the sum (TwoSum) and product (FMA).
    fn arithF64(self: *Cpu, comptime op: enum { add, sub, mul }, a: f64, b: f64) u64 {
        const r: f64 = switch (op) {
            .add => a + b,
            .sub => a - b,
            .mul => a * b,
        };
        if (std.math.isNan(r)) return exponent64;
        const sign: u64 = @as(u64, @bitCast(r)) & sign64;
        if (std.math.isInf(r)) {
            if (std.math.isInf(a) or std.math.isInf(b)) return @bitCast(r);
            // Rounding toward zero keeps results below 2^1024 finite. Scaled
            // by 1/4 (exactly), the result can be compared without overflowing.
            if (!self.stf.rndf64) {
                const quarter = switch (op) {
                    .add => a / 4 + b / 4,
                    .sub => a / 4 - b / 4,
                    .mul => a / 4 * b,
                };
                if (@abs(quarter) < 0x1p1022) return sign | (exponent64 - 1);
            }
            self.stf.lvf = true;
            return sign | exponent64;
        }
        const err: f64 = switch (op) {
            .add => twoSumError(a, b, r),
            .sub => twoSumError(a, -b, r),
            .mul => @mulAdd(f64, a, b, -r),
        };
        const exact_nonzero = switch (op) {
            .mul => a != 0 and b != 0,
            else => r != 0 or err != 0,
        };
        var f = r;
        if (!self.stf.rndf64 and err != 0 and (err < 0) != (f < 0)) f = std.math.nextAfter(f64, f, 0);
        const bits: u64 = @bitCast(f);
        if (bits & exponent64 == 0 and exact_nonzero) {
            self.stf.luf = true;
            return 0;
        }
        return bits;
    }

    // Double division (`__c28xabi_divd`): PREDIVF64 R0H,R2,R1,R3, 19 times
    // SUBC3F64 R2,R1,R3, POSTDIVF64 R1,R0H, with the dividend in R2 and the
    // divisor in R3. What the registers hold in between is not documented;
    // modelled as a restoring division of the mantissas, 3 quotient bits per
    // SUBC3F64: R2 is the partial remainder, R3 the divisor mantissa, R1 the
    // quotient bits under a marker bit that counts the steps, R0H a
    // `DivisionState`. 19 steps give the 57 quotient bits that round a double
    // correctly. Boundary cases as DIVF32.

    const DivisionState = packed struct(u32) {
        /// Biased exponent of the quotient when the dividend mantissa is at
        /// least the divisor mantissa (one less otherwise).
        exponent: i16,
        _reserved: u13 = 0,
        result: enum(u2) { finite, zero, infinite },
        negative: bool,
    };

    fn startDivision(self: *Cpu) void {
        const n_bits = self.r64(2);
        const d_bits = self.r64(3);
        const n = fpuOperand64(n_bits);
        const d = fpuOperand64(d_bits);
        var state: DivisionState = .{ .exponent = 0, .result = .finite, .negative = (n_bits ^ d_bits) & sign64 != 0 };
        if (n == 0 and d == 0) {
            self.stf.lvf = true;
            state.result = .zero;
        } else if (std.math.isInf(n) and std.math.isInf(d)) {
            self.stf.luf = true;
            state.result = .infinite;
        } else if (std.math.isInf(n) or d == 0) {
            self.stf.lvf = true;
            state.result = .infinite;
        } else if (std.math.isInf(d)) {
            self.stf.luf = true;
            state.result = .zero;
        } else if (n == 0) {
            state.result = .zero;
        }
        const hidden: u64 = 1 << 52;
        if (state.result == .finite) {
            const n_exp: i16 = @intCast((n_bits & exponent64) >> 52);
            const d_exp: i16 = @intCast((d_bits & exponent64) >> 52);
            state.exponent = n_exp - d_exp + 1023;
            self.setR64(2, hidden | (n_bits & (hidden - 1)));
            self.setR64(3, hidden | (d_bits & (hidden - 1)));
        } else {
            self.setR64(2, 0);
            self.setR64(3, 0);
        }
        self.setR64(1, 1);
        self.rh[0] = @bitCast(state);
    }

    /// IDIV operand: RxH, or the pair RxH:RyH (high half first) of the 64-bit
    /// forms.
    fn idivPair(self: *const Cpu, wide: bool, high: u3, low: u3) IdivOperand {
        return .{ .bits = if (wide) @as(u64, self.rh[high]) << 32 | self.rh[low] else self.rh[high] };
    }

    fn setIdivPair(self: *Cpu, wide: bool, high: u3, low: u3, v: u64) void {
        if (wide) {
            self.rh[high] = @truncate(v >> 32);
            self.rh[low] = @truncate(v);
        } else self.rh[high] = @truncate(v);
    }

    fn idivNumerator(self: *const Cpu, wide: bool) IdivOperand {
        return self.idivPair(wide, 1, 0);
    }

    fn idivDenominator(self: *const Cpu, wide: bool) IdivOperand {
        return self.idivPair(wide, 3, 5);
    }

    fn idivRemainder(self: *const Cpu, wide: bool) IdivOperand {
        return self.idivPair(wide, 2, 4);
    }

    fn setIdivNumerator(self: *Cpu, wide: bool, v: u64) void {
        self.setIdivPair(wide, 1, 0, v);
    }

    fn setIdivDenominator(self: *Cpu, wide: bool, v: u64) void {
        self.setIdivPair(wide, 3, 5, v);
    }

    fn setIdivRemainder(self: *Cpu, wide: bool, v: u64) void {
        self.setIdivPair(wide, 2, 4, v);
    }

    fn divisionStep(self: *Cpu) void {
        var remainder = self.r64(2);
        const bit = remainder >= self.r64(3);
        if (bit) remainder -= self.r64(3);
        self.setR64(2, remainder << 1);
        self.setR64(1, self.r64(1) << 1 | @intFromBool(bit));
    }

    /// Quotient rounded as RNDF64 says, overflow to infinity (LVF), underflow
    /// to +0 (LUF).
    fn finishDivision(self: *Cpu) u64 {
        const state: DivisionState = @bitCast(self.rh[0]);
        const sign: u64 = if (state.negative) sign64 else 0;
        switch (state.result) {
            .zero => return 0,
            .infinite => return sign | exponent64,
            .finite => {},
        }
        const marked = self.r64(1);
        const steps: u6 = @intCast(63 - @clz(marked | 1));
        const quotient = marked ^ (@as(u64, 1) << steps);
        if (quotient == 0) return 0;
        // quotient * 2^(1 - steps) is the ratio of the mantissas.
        const top: u6 = @intCast(63 - @clz(quotient));
        var exponent: i32 = @as(i32, state.exponent) + top + 1 - steps;
        var mantissa: u64 = undefined;
        if (top > 52) {
            const shift: u6 = top - 52;
            mantissa = quotient >> shift;
            const rest = quotient & ((@as(u64, 1) << shift) - 1);
            const half = @as(u64, 1) << (shift - 1);
            const sticky = rest & (half - 1) != 0 or self.r64(2) != 0;
            if (self.stf.rndf64 and rest & half != 0 and (sticky or mantissa & 1 != 0)) {
                mantissa += 1;
                if (mantissa >> 53 != 0) {
                    mantissa >>= 1;
                    exponent += 1;
                }
            }
        } else {
            mantissa = quotient << (52 - top);
        }
        if (exponent >= 0x7FF) {
            self.stf.lvf = true;
            return sign | exponent64;
        }
        if (exponent <= 0) {
            self.stf.luf = true;
            return 0;
        }
        return sign | @as(u64, @intCast(exponent)) << 52 | (mantissa & ((1 << 52) - 1));
    }

    /// CMPF32 flags. Operands as `fpuOperand` gives them: -0 and denormals
    /// compare as 0, NaN as infinity.
    fn compareF32(self: *Cpu, a: f32, b: f32) void {
        self.stf.zf = a == b;
        self.stf.nf = a < b;
    }

    /// MAXF32 / MINF32 comparison of RaH (`a`) with RbH (`b`): sets the flags
    /// as CMPF32 and returns whether RaH takes RbH.
    fn minMaxTaken(self: *Cpu, is_max: bool, a_bits: u32, b_bits: u32) bool {
        const a = fpuOperand(a_bits);
        const b = fpuOperand(b_bits);
        self.compareF32(a, b);
        return if (is_max) a < b else a > b;
    }

    /// DIVF32 with the SPRUHS1 boundary cases: 0/0 is 0 (LVF), x/0 and inf/x
    /// infinity (LVF), x/inf 0 (LUF), inf/inf infinity (LUF).
    fn divideTmu(self: *Cpu, b: f32, c: f32) u32 {
        const sign: u32 = (@as(u32, @bitCast(b)) ^ @as(u32, @bitCast(c))) & 0x8000_0000;
        const b_inf = std.math.isInf(b);
        const c_inf = std.math.isInf(c);
        if (b == 0 and c == 0) {
            self.stf.lvf = true;
            return 0;
        }
        if (b_inf and c_inf) {
            self.stf.luf = true;
            return sign | 0x7F80_0000;
        }
        if (b_inf or c == 0) {
            self.stf.lvf = true;
            return sign | 0x7F80_0000;
        }
        if (c_inf) {
            self.stf.luf = true;
            return 0;
        }
        return self.finishTmu(b / c, @as(f64, b) / c);
    }

    /// Final rounding of a TMU result: to nearest, overflow to infinity (LVF),
    /// underflow to +0 (LUF), never -0 or NaN.
    fn finishTmu(self: *Cpu, nearest: f32, wide: f64) u32 {
        if (std.math.isNan(wide)) return 0x7F80_0000;
        var bits: u32 = @bitCast(nearest);
        if (std.math.isInf(nearest) and !std.math.isInf(wide)) self.stf.lvf = true;
        if (bits & 0x7F80_0000 == 0) {
            if (wide != 0) self.stf.luf = true;
            bits = 0;
        }
        return bits;
    }

    pub fn arithF32(self: *Cpu, comptime op: enum { add, sub, mul }, a: f32, b: f32) u32 {
        const wa: f64 = a;
        const wb: f64 = b;
        return switch (op) {
            .add => self.finishF32(a + b, wa + wb),
            .sub => self.finishF32(a - b, wa - wb),
            .mul => self.finishF32(a * b, wa * wb),
        };
    }

    /// Final rounding of an FPU result. `nearest` is the result rounded to
    /// nearest even, `wide` the same operation in double precision (exact for
    /// products and conversions, very close for sums). With RNDF32 = 0 the
    /// result is rounded toward zero instead. Results too large for a float
    /// overflow to infinity (LVF), whatever the rounding mode; results too small
    /// for a normal float are flushed to +0 (LUF).
    ///
    /// SPRUHS1 does not say what invalid operations (inf - inf, 0 * inf)
    /// return: modelled as +inf, as the FPU never generates a NaN.
    pub fn finishF32(self: *Cpu, nearest: f32, wide: f64) u32 {
        if (std.math.isNan(wide)) return 0x7F80_0000;
        const sign: u32 = @as(u32, @bitCast(nearest)) & 0x8000_0000;
        const overflow = !std.math.isInf(wide) and
            (if (self.stf.rndf32) std.math.isInf(nearest) else @abs(wide) >= 0x1p128);
        if (overflow) {
            self.stf.lvf = true;
            return sign | 0x7F80_0000;
        }
        var f = nearest;
        if (!self.stf.rndf32 and @abs(@as(f64, f)) > @abs(wide)) {
            f = std.math.nextAfter(f32, f, 0);
        }
        var bits: u32 = @bitCast(f);
        if (bits & 0x7F80_0000 == 0 and wide != 0) {
            self.stf.luf = true;
            bits = 0;
        }
        return bits;
    }
};

/// Conversion of an integral float to an integer, saturating at the type
/// bounds; NaN converts to 0.
fn floatToInt(comptime T: type, f: anytype) T {
    if (std.math.isNan(f)) return 0;
    const F = @TypeOf(f);
    // maxInt + 1 is a power of two, exact in any float type.
    const above: F = comptime @floatFromInt(std.math.maxInt(T) + 1);
    if (f >= above) return std.math.maxInt(T);
    if (f <= @as(F, std.math.minInt(T))) return std.math.minInt(T);
    return @intFromFloat(f);
}

/// Rounding to the nearest integer, ties to even (F32TOI16R / F32TOUI16R).
fn roundHalfEven(f: f32) f32 {
    const r = @round(f);
    return if (@abs(r - f) == 0.5) 2.0 * @round(f / 2.0) else r;
}

fn i16ToF32(v: u16) u32 {
    return @bitCast(@as(f32, @floatFromInt(@as(i16, @bitCast(v)))));
}

/// Floating-point operand as the FPU reads it: a denormal is a zero, a NaN an
/// infinity (sign kept).
/// 32- or 64-bit two's complement IDIV operand.
const IdivOperand = struct {
    bits: u64,

    fn negative(self: IdivOperand, wide: bool) bool {
        const sign_bit: u6 = if (wide) 63 else 31;
        return (self.bits >> sign_bit) & 1 != 0;
    }

    /// Absolute value, as an unsigned number (the most negative value stays).
    fn magnitude(self: IdivOperand, wide: bool) u64 {
        if (!self.negative(wide)) return self.bits;
        return if (wide) 0 -% self.bits else (0 -% self.bits) & std.math.maxInt(u32);
    }
};

/// One restoring division step of SUBC4UI32 / SUBC2UI64: the next numerator
/// bit (MSB of `num`) shifted into the remainder, which is reduced by `den`
/// when it reaches it; the quotient bit shifted into `num`.
fn idivStep(comptime T: type, rem: *T, num: *T, den: T) void {
    const Wide = @Int(.unsigned, @bitSizeOf(T) + 1);
    const shifted = @as(Wide, rem.*) << 1 | num.* >> (@bitSizeOf(T) - 1);
    const bit = shifted >= den;
    rem.* = @truncate(if (bit) shifted - den else shifted);
    num.* = num.* << 1 | @intFromBool(bit);
}

pub fn fpuOperand(bits: u32) f32 {
    const exponent = bits & 0x7F80_0000;
    const v = if (exponent == 0)
        bits & 0x8000_0000
    else if (exponent == 0x7F80_0000)
        bits & 0xFF80_0000
    else
        bits;
    return @bitCast(v);
}

/// MAXF32 / MINF32 result: NaN becomes an infinity, a denormal +0.
fn fpuResult(bits: u32) u32 {
    const exponent = bits & 0x7F80_0000;
    if (exponent == 0 and bits & 0x007F_FFFF != 0) return 0;
    if (exponent == 0x7F80_0000) return bits & 0xFF80_0000;
    return bits;
}

const sign64: u64 = 1 << 63;
const exponent64: u64 = 0x7FF0_0000_0000_0000;

/// `fpuOperand` for doubles.
fn fpuOperand64(bits: u64) f64 {
    const exponent = bits & exponent64;
    const v = if (exponent == 0)
        bits & sign64
    else if (exponent == exponent64)
        bits & (sign64 | exponent64)
    else
        bits;
    return @bitCast(v);
}

/// `fpuResult` for doubles.
fn fpuResult64(bits: u64) u64 {
    const exponent = bits & exponent64;
    if (exponent == 0 and bits & ~(sign64 | exponent64) != 0) return 0;
    if (exponent == exponent64) return bits & (sign64 | exponent64);
    return bits;
}

/// FRACF32 / FRACF64: x - trunc(x) (exact), with the sign of x; +0 for
/// integral values and infinities.
fn fraction(x: anytype) @TypeOf(x) {
    if (std.math.isInf(x)) return 0;
    const f = x - @trunc(x);
    return if (f == 0) 0 else f;
}

/// Rounding error of the sum `s` = a + b (TwoSum): a + b - s, exact when the
/// sum does not overflow.
fn twoSumError(a: f64, b: f64, s: f64) f64 {
    const b_part = s - a;
    const a_part = s - b_part;
    return (a - a_part) + (b - b_part);
}

/// Double whose upper 16 bits are `imm` (the #16F immediate of the FPU64
/// forms). SPRUHS1 describes it as the upper half of a float, but `cl2000`
/// encodes the upper 16 bits of the double (0.5 as 0x3FE0).
fn doubleHi(imm: u32) f64 {
    return fpuOperand64(@as(u64, imm) << 48);
}

/// Float whose upper 16 bits are `imm` (the #16FHi immediate form).
pub fn floatHi(imm: u32) f32 {
    return fpuOperand(imm << 16);
}
