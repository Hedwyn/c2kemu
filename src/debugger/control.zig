//! Debugger run control: stops, resumes and steps the emulated CPU on behalf of
//! a debugger front end (the DAP server), independently of its protocol.
//!
//! The emulation thread runs the CPU in slices (`runSlice`), as without a
//! debugger. The CPU stops on breakpoints and watchpoints (`points.zig`), on
//! ESTOP0/ESTOP1, after a step, or on a halt request from any thread
//! (`requestHalt`, looked at between slices: within one slice of emulated
//! time). A stopped emulation thread waits in `waitResume` until the front end
//! sends a `Command`. Everything that touches the CPU, memory or the point sets
//! runs on the emulation thread or while it waits: other threads go through
//! `exclusive`.
//!
//! Source-level steps are driven by a `Stepper` (`stepping.zig`), asked
//! before each instruction whether to step, run to an address or stop; the
//! instructions it steps through run in slices too, so halt requests and
//! other threads' jobs are served during long steps. User breakpoints may be
//! conditional: a `BreakpointFilter` decides whether a hit stops.
//!
//! Peripherals freeze while the CPU is stopped: devices only advance with
//! emulated time. Per-peripheral emulation modes (FREE / SOFT bits keeping a
//! timer running on halt) are not modelled.
//!
//! @date: 16.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const cpu_mod = @import("../cpu.zig");
const memory = @import("../memory.zig");
const decode_mod = @import("../decode.zig");
const points = @import("points.zig");

const Cpu = cpu_mod.Cpu;
const Address = memory.Address;

/// Why the CPU stopped.
pub const Stop = union(enum) {
    /// Start of the run: held until the front end is configured.
    entry,
    /// Halt request (`requestHalt`).
    pause,
    /// End of a `Command.step`.
    step,
    /// User breakpoint, or the end of a `Command.run_to`; PC on it.
    breakpoint: Address,
    watchpoint: points.Hit,
    /// ESTOP0 / ESTOP1 at the given address; PC already past it.
    software_breakpoint: Address,
    /// Caught exception (`setExceptions`).
    exception: points.Exception,
};

/// What the front end asks a stopped CPU to do.
pub const Command = union(enum) {
    /// Run until the next stop.
    resume_run,
    /// Execute one instruction (an RPT-repeated one with all its repetitions,
    /// an interrupt entry if one is taken).
    step,
    /// Run until PC reaches `pc` with SP at most `max_sp` (step over a call,
    /// step out of a function), or until another stop.
    run_to: RunTo,
    /// Step as `stepper` says until it stops (ends with `Stop.step`) or
    /// another stop. The stepper must stay valid until the CPU stops.
    step_with: Stepper,
    /// Stop the run (end of the debug session).
    terminate,
};

/// Drives a `Command.step_with`.
pub const Stepper = struct {
    ctx: *anyopaque,
    /// Called on the emulation thread, the CPU between two instructions:
    /// what to do next.
    next: *const fn (ctx: *anyopaque, control: *Control) StepAction,
};

pub const StepAction = union(enum) {
    /// Execute the instruction at PC.
    step,
    /// Run until PC reaches the address (or another stop), then ask again.
    run_to: RunTo,
    /// End the command: `Stop.step`.
    stop,
};

/// Decides whether a user breakpoint hit stops the CPU (conditions, hit
/// counts, log points). Called on the emulation thread.
pub const BreakpointFilter = struct {
    ctx: *anyopaque,
    stops: *const fn (ctx: *anyopaque, control: *Control, pc: Address) bool,
};

pub const RunTo = struct {
    pc: Address,
    /// The C28x stack grows upwards: deeper frames (recursion) have a higher
    /// SP and do not stop.
    max_sp: u16 = std.math.maxInt(u16),
};

pub const RunError = cpu_mod.Error || std.mem.Allocator.Error;

/// Called on the emulation thread.
pub const Hook = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, control: *Control) void,
};

/// Called with the address execution reached.
pub const SampleHook = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, pc: Address) void,
};

/// Runs the CPU up to a cycle count in place of `Cpu.run` (e.g. through
/// probes that look at every instruction), returning as `Cpu.run` does.
pub const Runner = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, cpu: *Cpu, max_cycles: u64) cpu_mod.Error!cpu_mod.Event,
};

/// Work run on the emulation thread for another thread (see `exclusive`).
const Job = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, control: *Control) void,
    done: bool = false,
    next: ?*Job = null,
};

pub const Control = struct {
    gpa: std.mem.Allocator,
    cpu: *Cpu,
    breakpoints: points.Breakpoints = .{},
    watches: points.Watches = .{},
    /// SP bound of the pending `run_to`.
    run_to_max_sp: ?u16 = null,
    /// Pending `step_with`.
    stepper: ?Stepper = null,
    /// The stepper's `run_to` is under way: the CPU runs freely meanwhile.
    stepper_running: bool = false,
    /// Null: every user breakpoint hit stops.
    breakpoint_filter: ?BreakpointFilter = null,
    /// Null: `Cpu.run`.
    runner: ?Runner = null,
    /// Set by any thread, taken between slices.
    halt_requested: std.atomic.Value(bool) = .init(false),
    /// Jobs posted by `exclusive`, taken between slices.
    jobs_pending: std.atomic.Value(bool) = .init(false),

    /// Guards the fields below.
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    io: std.Io,
    state: State = .running,
    /// Why the CPU last stopped, while `state` is `.stopped`.
    stop: ?Stop = null,
    command: ?Command = null,
    jobs: ?*Job = null,
    /// A front end may send commands. Without one (a run that clients attach
    /// to and detach from), a stop other than `entry` resumes at once: nobody
    /// would resume it.
    attended: bool = true,

    /// Told when the CPU stops (front end `stopped` event), with the mutex
    /// held.
    on_stop: ?Hook = null,
    /// Called on the emulation thread when execution reaches an address set
    /// with `setSampleBreakpoint`, before any user breakpoint logic: the CPU
    /// state is that a log point at the address would see.
    sampler: ?SampleHook = null,

    pub const State = enum {
        running,
        /// Waiting in `waitResume`: the CPU and memory belong to the thread
        /// holding the mutex.
        stopped,
        /// The run is over: `waitResume` and `exclusive` no longer wait.
        exited,
    };

    pub fn init(gpa: std.mem.Allocator, io: std.Io, cpu: *Cpu) Control {
        return .{ .gpa = gpa, .io = io, .cpu = cpu };
    }

    /// Hands the point sets to the CPU and memory. `self` must not move
    /// afterwards.
    pub fn attach(self: *Control) !void {
        self.cpu.setBreakpoints(&self.breakpoints);
        try self.cpu.mem.applyWatches(self.gpa, &self.watches);
    }

    pub fn detach(self: *Control) void {
        self.cpu.setBreakpoints(null);
        // Without watches, nothing is allocated.
        self.cpu.mem.applyWatches(self.gpa, null) catch unreachable;
        self.cpu.mem.debug_halt = .none;
    }

    pub fn deinit(self: *Control) void {
        self.breakpoints.deinit(self.gpa);
        self.watches.deinit(self.gpa);
    }

    // Points: emulation thread, or through `exclusive`.

    pub fn setBreakpoint(self: *Control, pc: Address) !void {
        if (try self.breakpoints.add(self.gpa, pc, .user)) self.cpu.mem.invalidateCode(pc);
    }

    pub fn clearBreakpoint(self: *Control, pc: Address) void {
        if (self.breakpoints.remove(pc, .user)) self.cpu.mem.invalidateCode(pc);
    }

    /// Makes `sampler` run each time execution reaches `pc`, without
    /// stopping. Not seen while single-stepping.
    pub fn setSampleBreakpoint(self: *Control, pc: Address) !void {
        if (try self.breakpoints.add(self.gpa, pc, .sample)) self.cpu.mem.invalidateCode(pc);
    }

    pub fn clearSampleBreakpoint(self: *Control, pc: Address) void {
        if (self.breakpoints.remove(pc, .sample)) self.cpu.mem.invalidateCode(pc);
    }

    pub fn clearBreakpoints(self: *Control) void {
        for (self.breakpoints.entries.keys()) |pc| self.cpu.mem.invalidateCode(pc);
        self.breakpoints.entries.clearRetainingCapacity();
    }

    fn clearTemporary(self: *Control) void {
        var i: usize = 0;
        while (i < self.breakpoints.entries.count()) {
            const pc = self.breakpoints.entries.keys()[i];
            if (self.breakpoints.entries.values()[i].temporary) {
                if (self.breakpoints.remove(pc, .temporary)) {
                    self.cpu.mem.invalidateCode(pc);
                    continue;
                }
            }
            i += 1;
        }
        self.run_to_max_sp = null;
    }

    /// Adds a watchpoint; returns its index (`points.Hit.index`).
    pub fn addWatch(self: *Control, watch: points.Watch) !usize {
        std.debug.assert(watch.len > 0);
        try self.watches.items.append(self.gpa, watch);
        errdefer _ = self.watches.items.pop();
        try self.cpu.mem.applyWatches(self.gpa, &self.watches);
        return self.watches.items.items.len - 1;
    }

    /// Removes every watchpoint.
    pub fn clearWatches(self: *Control) void {
        self.watches.items.clearRetainingCapacity();
        // Without watches, nothing is allocated.
        self.cpu.mem.applyWatches(self.gpa, null) catch unreachable;
    }

    /// Exceptions the CPU stops on.
    pub fn setExceptions(self: *Control, exceptions: points.Exceptions) void {
        self.cpu.mem.catch_exceptions = exceptions;
    }

    // Running: emulation thread.

    /// Runs the CPU until `max_cycles` or a stop. Debugger stops are returned
    /// (the CPU then waits for `execute`); other CPU events cannot happen.
    pub fn runSlice(self: *Control, max_cycles: u64) RunError!?Stop {
        if (self.stepper != null and !self.stepper_running) return self.continueStepping(max_cycles, false);
        const cpu = self.cpu;
        while (true) {
            const event = if (self.runner) |runner| try runner.call(runner.ctx, cpu, max_cycles) else try cpu.run(max_cycles);
            const at_breakpoint = event == .debug_halt and cpu.mem.debug_halt == .breakpoint;
            const stop = try self.stopOf(event);
            // A breakpoint that did not stop (sample point, log point, hit
            // count): the slice goes on rather than going through the run
            // loop's work between slices at each hit.
            if (stop != null or !at_breakpoint or self.stepper != null or cpu.cycles >= max_cycles) return stop;
        }
    }

    /// Steps under the stepper until it stops, another stop, `max_cycles`
    /// (null: the CPU runs on) or a `run_to` of the stepper (null too: the
    /// CPU runs freely until its breakpoint). `off_breakpoint`: PC is where
    /// the CPU stopped, a breakpoint there is not hit again.
    fn continueStepping(self: *Control, max_cycles: u64, off_breakpoint: bool) RunError!?Stop {
        const cpu = self.cpu;
        var bypass = off_breakpoint;
        while (true) {
            if (!bypass) if (self.breakpoints.entries.get(cpu.pc)) |owners| {
                if (owners.user and self.userBreakpointStops(cpu.pc)) {
                    self.clearTemporary();
                    return .{ .breakpoint = cpu.pc };
                }
            };
            bypass = false;
            const stepper = self.stepper orelse return .step;
            switch (stepper.next(stepper.ctx, self)) {
                .stop => {
                    self.clearTemporary();
                    return .step;
                },
                .step => if (try self.stopOf(try cpu.stepBypassing())) |stop| return stop,
                .run_to => |target| {
                    try self.addTemporary(target);
                    self.stepper_running = true;
                    return self.stopOf(try cpu.stepBypassing());
                },
            }
            if (cpu.cycles >= max_cycles) return null;
        }
    }

    fn addTemporary(self: *Control, target: RunTo) !void {
        if (try self.breakpoints.add(self.gpa, target.pc, .temporary)) self.cpu.mem.invalidateCode(target.pc);
        self.run_to_max_sp = target.max_sp;
    }

    fn userBreakpointStops(self: *Control, pc: Address) bool {
        const filter = self.breakpoint_filter orelse return true;
        return filter.stops(filter.ctx, self, pc);
    }

    /// The stop `event` (from `Cpu.run` or `Cpu.step`) amounts to, null for
    /// none. A breakpoint reached by `run_to` deeper than its frame is passed
    /// over.
    fn stopOf(self: *Control, event: cpu_mod.Event) cpu_mod.Error!?Stop {
        const cpu = self.cpu;
        switch (event) {
            .none => return null,
            .software_breakpoint => return .{ .software_breakpoint = cpu.pc -% 1 },
            .debug_halt => {},
        }
        const halt = cpu.mem.debug_halt;
        cpu.mem.debug_halt = .none;
        switch (halt) {
            .none => unreachable,
            .watchpoint => {
                self.clearTemporary();
                const hit = cpu.mem.watch_hit.?;
                cpu.mem.watch_hit = null;
                return .{ .watchpoint = hit };
            },
            // Only set when the CLI asks for it, which a debugger does not.
            .null_exec => return .pause,
            // The run loop looks at `Memory.run_stop` itself.
            .run_stop => return null,
            .exception => {
                self.clearTemporary();
                const exception = cpu.mem.caught.?;
                cpu.mem.caught = null;
                return .{ .exception = exception };
            },
            .breakpoint => {
                const owners = self.breakpoints.entries.get(cpu.pc).?;
                if (owners.sample) if (self.sampler) |hook| hook.call(hook.ctx, cpu.pc);
                if (owners.user and self.userBreakpointStops(cpu.pc)) {
                    self.clearTemporary();
                    return .{ .breakpoint = cpu.pc };
                }
                // A `run_to` deeper than its frame (recursive call) or a
                // user breakpoint that does not stop: go on past it.
                if (!owners.temporary or cpu.sp > self.run_to_max_sp orelse std.math.maxInt(u16))
                    return self.stopOf(try cpu.stepBypassing());
                self.clearTemporary();
                if (self.stepper != null) {
                    // The stepper's `run_to` is over: it decides what follows.
                    self.stepper_running = false;
                    return null;
                }
                return .{ .breakpoint = cpu.pc };
            },
        }
    }

    /// Carries out `command` on the stopped CPU. Returns the stop it ended
    /// with when it completed at once (`step`), null when the CPU runs on
    /// (then through `runSlice`).
    pub fn execute(self: *Control, command: Command) !?Stop {
        const cpu = self.cpu;
        // A reset held by a caught watchdog reset happens first.
        cpu.releaseHeldReset();
        switch (command) {
            .resume_run => {},
            .step => return try self.stopOf(try cpu.stepBypassing()) orelse .step,
            .run_to => |target| try self.addTemporary(target),
            .step_with => |stepper| {
                self.stepper = stepper;
                return self.continueStepping(cpu.cycles +| stepping_slice_cycles, true);
            },
            .terminate => return null,
        }
        // Off the breakpoint the CPU stopped on, if any.
        return self.stopOf(try cpu.stepBypassing());
    }

    /// Cycles a `step_with` runs before the CPU is handed to the run loop.
    const stepping_slice_cycles = 100_000;

    /// The command under way is over: its temporary breakpoint and stepper
    /// go.
    fn endCommand(self: *Control) void {
        self.clearTemporary();
        self.stepper = null;
        self.stepper_running = false;
    }

    /// `run_to` target stepping over the instruction at PC when it is a call:
    /// the instruction after it, in the current frame. Null for other
    /// instructions (a step does).
    pub fn stepOverTarget(self: *Control) ?RunTo {
        const cpu = self.cpu;
        const w0 = cpu.mem.peek16(cpu.pc) catch return null;
        const w1 = cpu.mem.peek16(cpu.pc +% 1) catch 0;
        const instr = decode_mod.decode(w0, w1) orelse return null;
        return switch (instr.op) {
            .lcr_imm22, .lcr_xarn, .lc_imm22, .lc_xar7, .ffc_imm22, .xcall_al, .xcall_pma_arpn, .xcall_pma_cond => .{
                .pc = cpu.pc +% instr.size,
                .max_sp = cpu.sp,
            },
            else => null,
        };
    }

    /// `run_to` target leaving the current function, called by LCR: RPC holds
    /// its return address until it returns (callees save and restore it).
    /// Functions entered otherwise (interrupts, LC) need the unwinder.
    pub fn stepOutTarget(self: *Control) RunTo {
        return .{ .pc = self.cpu.rpc, .max_sp = self.cpu.sp };
    }

    // Threads.

    /// Any thread: the CPU stops at the end of the current slice.
    pub fn requestHalt(self: *Control) void {
        self.halt_requested.store(true, .release);
    }

    /// Emulation thread, between slices: runs the jobs of other threads and
    /// returns the halt request, if any.
    pub fn betweenSlices(self: *Control) ?Stop {
        if (self.jobs_pending.load(.acquire)) self.runJobs();
        if (self.halt_requested.swap(false, .acq_rel)) return .pause;
        return null;
    }

    fn runJobs(self: *Control) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.jobs_pending.store(false, .release);
        while (self.jobs) |job| {
            self.jobs = job.next;
            job.call(job.ctx, self);
            job.done = true;
        }
        self.changed.broadcast(self.io);
    }

    /// Emulation thread: publishes `first` and waits for commands until one
    /// lets the CPU run on. Returns false on `terminate`. The caller restarts
    /// wall clock pacing from the current emulated time when it returns true.
    pub fn waitResume(self: *Control, first: Stop) !bool {
        var stop = first;
        while (true) {
            self.endCommand();
            const command = blk: {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                self.state = .stopped;
                self.stop = stop;
                self.command = null;
                if (self.on_stop) |hook| hook.call(hook.ctx, self);
                self.changed.broadcast(self.io);
                while (self.command == null) {
                    if (!self.attended and stop != .entry) {
                        self.command = .resume_run;
                        break;
                    }
                    self.changed.waitUncancelable(self.io, &self.mutex);
                }
                const command = self.command.?;
                self.state = .running;
                self.stop = null;
                break :blk command;
            };
            if (command == .terminate) return false;
            stop = try self.execute(command) orelse return true;
        }
    }

    /// Emulation thread: the run is over.
    pub fn exit(self: *Control) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.state = .exited;
        // Jobs posted meanwhile run here: nothing else would.
        while (self.jobs) |job| {
            self.jobs = job.next;
            job.call(job.ctx, self);
            job.done = true;
        }
        self.changed.broadcast(self.io);
    }

    /// Other threads: sends `command` to the stopped CPU. False when it is not
    /// stopped.
    pub fn send(self: *Control, command: Command) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.state != .stopped or self.command != null) return false;
        self.command = command;
        self.changed.broadcast(self.io);
        return true;
    }

    /// Any thread: whether a front end drives the run (`attended`). Leaving
    /// resumes a CPU stopped other than at `entry`.
    pub fn setAttended(self: *Control, attended: bool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.attended = attended;
        self.changed.broadcast(self.io);
    }

    pub fn isAttended(self: *Control) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.attended;
    }

    /// Other threads: whether the CPU waits for a command (and none is sent
    /// yet).
    pub fn isStopped(self: *Control) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.state == .stopped and self.command == null;
    }

    /// Other threads: waits until the CPU is stopped or the run is over.
    pub fn waitStopped(self: *Control) State {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // A command sent and not taken yet: the CPU is about to run.
        while (self.state == .running or (self.state == .stopped and self.command != null))
            self.changed.waitUncancelable(self.io, &self.mutex);
        return self.state;
    }

    /// Other threads: runs `func(ctx, control)` with exclusive access to the
    /// CPU, memory and point sets: at once when the CPU is stopped, else on
    /// the emulation thread between two slices (this thread waits).
    pub fn exclusive(self: *Control, ctx: anytype, comptime func: fn (@TypeOf(ctx), *Control) void) void {
        const Ctx = @TypeOf(ctx);
        const gen = struct {
            fn call(erased: *anyopaque, control: *Control) void {
                const typed: Ctx = @ptrCast(@alignCast(erased));
                func(typed, control);
            }
        };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.state != .running) {
            func(ctx, self);
            return;
        }
        var job: Job = .{ .ctx = @ptrCast(ctx), .call = gen.call, .next = self.jobs };
        self.jobs = &job;
        self.jobs_pending.store(true, .release);
        while (!job.done) self.changed.waitUncancelable(self.io, &self.mutex);
    }
};

// Tests.

const testing = std.testing;
const test_device = @import("../device/root.zig").f28p65x;

/// CPU with `code` at 0x8000 and a debugger attached.
const Bench = struct {
    mem: memory.Memory,
    cpu: Cpu,
    control: Control,

    fn init(code: []const u16) !*Bench {
        const b = try testing.allocator.create(Bench);
        errdefer testing.allocator.destroy(b);
        b.mem = try memory.Memory.init(testing.allocator, test_device.regions);
        for (code, 0..) |word, k| try b.mem.write16(@intCast(0x8000 + k), word);
        b.cpu = Cpu.init(&b.mem, 0x8000);
        b.control = .init(testing.allocator, testing.io, &b.cpu);
        try b.control.attach();
        return b;
    }

    fn deinit(b: *Bench) void {
        b.control.deinit();
        b.mem.deinit(testing.allocator);
        testing.allocator.destroy(b);
    }
};

/// MOVB ACC,#10; RPT #3 || NOP; loop: SUBB ACC,#1; BF loop,GEQ; ESTOP0.
const loop_program = [_]u16{ 0x020A, 0xF603, 0x7700, 0x1901, 0x56C3, 0xFFFF, 0x7625 };

test "breakpoint: hit before executing, resume executes it, hit again" {
    var reference = try Bench.init(&loop_program);
    defer reference.deinit();
    reference.control.detach();
    // ACC at each pass through the loop start.
    var passes: std.ArrayList(u32) = .empty;
    defer passes.deinit(testing.allocator);
    while (true) {
        if (reference.cpu.pc == 0x8003) try passes.append(testing.allocator, reference.cpu.acc);
        if (try reference.cpu.step() != .none) break;
    }

    var b = try Bench.init(&loop_program);
    defer b.deinit();
    try b.control.setBreakpoint(0x8003);
    var hits: u32 = 0;
    var stop = try b.control.runSlice(1_000_000);
    while (stop) |s| switch (s) {
        .breakpoint => |pc| {
            try testing.expectEqual(0x8003, pc);
            try testing.expectEqual(0x8003, b.cpu.pc);
            try testing.expectEqual(passes.items[hits], b.cpu.acc);
            hits += 1;
            stop = try b.control.execute(.resume_run) orelse try b.control.runSlice(1_000_000);
        },
        .software_breakpoint => break,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(passes.items.len, hits);
    try testing.expect(hits > 1);
    // Same execution as without the debugger.
    try testing.expectEqual(reference.cpu.cycles, b.cpu.cycles);
    try testing.expectEqual(reference.cpu.instructions, b.cpu.instructions);
}

test "breakpoint on the instruction RPT repeats: the repeat applies after resuming" {
    var reference = try Bench.init(&loop_program);
    defer reference.deinit();
    reference.control.detach();
    while (try reference.cpu.step() == .none) {}

    var b = try Bench.init(&loop_program);
    defer b.deinit();
    try b.control.setBreakpoint(0x8002);
    try testing.expectEqual(Stop{ .breakpoint = 0x8002 }, (try b.control.runSlice(1_000_000)).?);
    try testing.expectEqual(3, b.cpu.rptc);
    b.control.clearBreakpoint(0x8002);
    try testing.expectEqual(Stop{ .software_breakpoint = 0x8006 }, (try b.control.execute(.resume_run) orelse try b.control.runSlice(1_000_000)).?);
    try testing.expectEqual(reference.cpu.cycles, b.cpu.cycles);
    try testing.expectEqual(reference.cpu.instructions, b.cpu.instructions);
}

test "breakpoint set on code already decoded into blocks" {
    var b = try Bench.init(&loop_program);
    defer b.deinit();
    // A few loop passes in blocks first.
    try testing.expectEqual(null, try b.control.runSlice(40));
    try b.control.setBreakpoint(0x8003);
    try testing.expectEqual(Stop{ .breakpoint = 0x8003 }, (try b.control.runSlice(1_000_000)).?);
    b.control.clearBreakpoints();
    try testing.expectEqual(Stop{ .software_breakpoint = 0x8006 }, (try b.control.execute(.resume_run) orelse try b.control.runSlice(1_000_000)).?);
}

test "step: one instruction per step, off a breakpoint too" {
    var b = try Bench.init(&loop_program);
    defer b.deinit();
    try b.control.setBreakpoint(0x8000);
    try testing.expectEqual(Stop{ .breakpoint = 0x8000 }, (try b.control.runSlice(1_000_000)).?);
    try testing.expectEqual(Stop.step, (try b.control.execute(.step)).?);
    try testing.expectEqual(0x8001, b.cpu.pc);
    try testing.expectEqual(10, b.cpu.acc);
    // RPT and the instruction it repeats: one step each.
    try testing.expectEqual(Stop.step, (try b.control.execute(.step)).?);
    try testing.expectEqual(Stop.step, (try b.control.execute(.step)).?);
    try testing.expectEqual(0x8003, b.cpu.pc);
}

test "watchpoint: stops after the access, on writes only when asked" {
    // MOVW DP,#0x240 (0x9000); MOV @0,#5; MOV AL,@0; ESTOP0.
    var b = try Bench.init(&.{ 0x761F, 0x0240, 0x2800, 0x0005, 0x9200, 0x7625 });
    defer b.deinit();
    _ = try b.control.addWatch(.{ .start = 0x9000, .len = 1, .access = .write });
    const stop = (try b.control.runSlice(1_000_000)).?;
    try testing.expectEqual(points.Hit{ .index = 0, .addr = 0x9000, .access = .write }, stop.watchpoint);
    try testing.expectEqual(0x8004, b.cpu.pc);
    try testing.expectEqual(5, try b.mem.read16(0x9000));
    // Reads not watched: on to ESTOP0.
    try testing.expectEqual(Stop{ .software_breakpoint = 0x8005 }, (try b.control.execute(.resume_run) orelse try b.control.runSlice(1_000_000)).?);
    try testing.expectEqual(5, b.cpu.al());
}

test "watchpoint on a page holding code: fetches are not reported, code stays cached" {
    // MOV AL,@0x3F with DP 0x200 (0x803F, on the code page); ESTOP0.
    var b = try Bench.init(&.{ 0x761F, 0x0200, 0x923F, 0x7625 });
    defer b.deinit();
    try b.mem.write16(0x803F, 7);
    _ = try b.control.addWatch(.{ .start = 0x8000, .len = 0x40, .access = .read });
    const stop = (try b.control.runSlice(1_000_000)).?;
    try testing.expectEqual(points.Hit{ .index = 0, .addr = 0x803F, .access = .read }, stop.watchpoint);
    try testing.expectEqual(7, b.cpu.al());
    try testing.expect(b.mem.codeGeneration(0x8000) != null);
}

test "breakpoint on a hooked function entry: resuming runs the hook" {
    const hooks = @import("../hooks.zig");
    // LCR 0x8010; ESTOP0 ... 0x8010: hooked, returns at once.
    var code: [0x11]u16 = @splat(0x7700);
    code[0] = 0x7640;
    code[1] = 0x8010;
    code[2] = 0x7625;
    var b = try Bench.init(&code);
    defer b.deinit();
    var table: hooks.Table = .{};
    defer table.deinit(testing.allocator);
    try table.add(testing.allocator, .{ .name = "f", .address = 0x8010, .handler = hooks.return_at_once });
    b.cpu.attachHooks(&table);
    try b.control.setBreakpoint(0x8010);
    try testing.expectEqual(Stop{ .breakpoint = 0x8010 }, (try b.control.runSlice(1_000_000)).?);
    try testing.expectEqual(0, table.hooks.items[0].calls);
    try testing.expectEqual(Stop{ .software_breakpoint = 0x8002 }, (try b.control.execute(.resume_run) orelse try b.control.runSlice(1_000_000)).?);
    try testing.expectEqual(1, table.hooks.items[0].calls);
}

test "watchpoint on a device register; debugger writes are not reported" {
    const pie_mod = @import("../pie.zig");
    const mmio = @import("../mmio.zig");
    // MOVW DP,#(PIE frame page); MOV AL,@(PIECTRL); ESTOP0.
    const dp: u16 = @intCast(pie_mod.base / 64);
    var b = try Bench.init(&.{ 0x761F, dp, 0x9200 | @as(u16, pie_mod.base % 64), 0x7625 });
    defer b.deinit();
    var pie: pie_mod.Pie = .{};
    try b.mem.attach(testing.allocator, pie_mod.base, pie_mod.frame_words, mmio.Device.of(pie_mod.Pie, &pie));
    _ = try b.control.addWatch(.{ .start = pie_mod.base, .len = 1, .access = .any });
    try b.mem.poke16(pie_mod.base, 1);
    try testing.expectEqual(points.Halt.none, b.mem.debug_halt);
    const stop = (try b.control.runSlice(1_000_000)).?;
    try testing.expectEqual(points.Hit{ .index = 0, .addr = pie_mod.base, .access = .read }, stop.watchpoint);
    try testing.expectEqual(0x8003, b.cpu.pc);
}

test "run_to over a call stops in the calling frame" {
    // LCR 0x8010; ESTOP0 ... 0x8010: LRETR.
    var code: [0x11]u16 = @splat(0x7700);
    code[0] = 0x7640;
    code[1] = 0x8010;
    code[2] = 0x7625;
    code[0x10] = 0x0006;
    var b = try Bench.init(&code);
    defer b.deinit();
    try b.control.setBreakpoint(0x8000);
    _ = (try b.control.runSlice(1_000_000)).?;
    const target = b.control.stepOverTarget().?;
    try testing.expectEqual(0x8002, target.pc);
    try testing.expectEqual(null, try b.control.execute(.{ .run_to = target }));
    try testing.expectEqual(Stop{ .breakpoint = 0x8002 }, (try b.control.runSlice(1_000_000)).?);
    try testing.expect(!b.control.breakpoints.contains(0x8002));
}

test "halt request from another thread stops between slices; exclusive access while running" {
    var b = try Bench.init(&.{0x6F00}); // SB $,UNC: endless loop.
    defer b.deinit();
    const Emulation = struct {
        fn run(control: *Control) !void {
            var limit: u64 = 0;
            while (true) {
                if (control.betweenSlices()) |stop| {
                    if (!try control.waitResume(stop)) break;
                }
                limit += 1000;
                if (try control.runSlice(limit)) |stop| {
                    if (!try control.waitResume(stop)) break;
                }
            }
            control.exit();
        }
    };
    const thread = try std.Thread.spawn(.{}, Emulation.run, .{&b.control});
    const Probe = struct {
        fn set(pc: *Address, control: *Control) void {
            control.setBreakpoint(pc.*) catch unreachable;
        }
    };
    var pc: Address = 0x9000;
    b.control.exclusive(&pc, Probe.set);
    b.control.requestHalt();
    try testing.expectEqual(Control.State.stopped, b.control.waitStopped());
    try testing.expectEqual(Stop.pause, b.control.stop.?);
    try testing.expect(b.control.breakpoints.contains(0x9000));
    try testing.expect(b.control.send(.resume_run));
    b.control.requestHalt();
    try testing.expectEqual(Control.State.stopped, b.control.waitStopped());
    try testing.expect(b.control.send(.terminate));
    thread.join();
    try testing.expectEqual(Control.State.exited, b.control.state);
}

/// Runs `control` until it stops, at most `max_cycles` from now.
fn runToStop(control: *Control, max_cycles: u64) !Stop {
    const limit = control.cpu.cycles + max_cycles;
    while (control.cpu.cycles < limit) {
        if (try control.runSlice(@min(limit, control.cpu.cycles + 100_000))) |stop| return stop;
    }
    return error.NoStop;
}

/// Counts its calls; stops at the `stop_at`th, runs to `run_to` at the first.
const TestStepper = struct {
    calls: u32 = 0,
    stop_at: u32,
    run_to: ?RunTo = null,

    fn stepper(self: *TestStepper) Stepper {
        return .{ .ctx = self, .next = next };
    }

    fn next(ctx: *anyopaque, _: *Control) StepAction {
        const self: *TestStepper = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (self.calls == self.stop_at) return .stop;
        if (self.calls == 1) if (self.run_to) |target| return .{ .run_to = target };
        return .step;
    }
};

test "step_with: steps and runs as the stepper says, then stops" {
    // LCR 0x8010; NOP; NOP; ESTOP0 ... 0x8010: NOP; LRETR.
    var code: [0x12]u16 = @splat(0x7700);
    code[0] = 0x7640;
    code[1] = 0x8010;
    code[4] = 0x7625;
    code[0x11] = 0x0006;
    var b = try Bench.init(&code);
    defer b.deinit();
    try b.control.setBreakpoint(0x8000);
    _ = try runToStop(&b.control, 1_000);

    // Over the call (run_to), then two steps: past both NOPs.
    var over: TestStepper = .{ .stop_at = 4, .run_to = b.control.stepOverTarget().? };
    const first = try b.control.execute(.{ .step_with = over.stepper() });
    const stop = first orelse try runToStop(&b.control, 1_000);
    try testing.expectEqual(Stop.step, stop);
    try testing.expectEqual(0x8004, b.cpu.pc);
    try testing.expectEqual(4, over.calls);
    try testing.expect(!b.control.breakpoints.contains(0x8002));

    // A user breakpoint met while stepping stops the step.
    b.control.endCommand();
    try b.control.setBreakpoint(0x8000);
    b.cpu.pc = 0x8002;
    try b.control.setBreakpoint(0x8003);
    var steps: TestStepper = .{ .stop_at = 100 };
    try testing.expectEqual(Stop{ .breakpoint = 0x8003 }, (try b.control.execute(.{ .step_with = steps.stepper() })).?);
}

test "breakpoint filter: hits it rejects run on" {
    var b = try Bench.init(&loop_program);
    defer b.deinit();
    const Filter = struct {
        hits: u32 = 0,
        fn stops(ctx: *anyopaque, _: *Control, _: Address) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.hits += 1;
            return self.hits == 3;
        }
    };
    var filter: Filter = .{};
    b.control.breakpoint_filter = .{ .ctx = &filter, .stops = Filter.stops };
    // Loop start: the third pass stops.
    try b.control.setBreakpoint(0x8003);
    try testing.expectEqual(Stop{ .breakpoint = 0x8003 }, try runToStop(&b.control, 1_000));
    try testing.expectEqual(3, filter.hits);
    try testing.expectEqual(8, b.cpu.acc);
}

test "sample breakpoint: the sampler sees what a log point there sees, nothing stops" {
    var b = try Bench.init(&loop_program);
    defer b.deinit();
    const Recorder = struct {
        accs: std.ArrayList(u32) = .empty,
        cpu: *Cpu,
        fn sample(ctx: *anyopaque, pc: Address) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            std.debug.assert(pc == 0x8003);
            self.accs.append(testing.allocator, self.cpu.acc) catch unreachable;
        }
        fn logPoint(ctx: *anyopaque, _: *Control, _: Address) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.accs.append(testing.allocator, self.cpu.acc) catch unreachable;
            return false;
        }
    };
    var sampled: Recorder = .{ .cpu = &b.cpu };
    defer sampled.accs.deinit(testing.allocator);
    var logged: Recorder = .{ .cpu = &b.cpu };
    defer logged.accs.deinit(testing.allocator);
    b.control.sampler = .{ .ctx = &sampled, .call = Recorder.sample };
    try b.control.setSampleBreakpoint(0x8003);
    try testing.expectEqual(Stop{ .software_breakpoint = 0x8006 }, try runToStop(&b.control, 1_000));
    try testing.expect(sampled.accs.items.len > 3);

    // Same run with a log point (a user breakpoint that never stops).
    b.cpu.pc = 0x8000;
    b.control.clearSampleBreakpoint(0x8003);
    try testing.expect(!b.control.breakpoints.contains(0x8003));
    b.control.breakpoint_filter = .{ .ctx = &logged, .stops = Recorder.logPoint };
    try b.control.setBreakpoint(0x8003);
    try testing.expectEqual(Stop{ .software_breakpoint = 0x8006 }, try runToStop(&b.control, 1_000));
    try testing.expectEqualSlices(u32, logged.accs.items, sampled.accs.items);

    // Both at once: the sampler first, the log point still sees every hit.
    b.cpu.pc = 0x8000;
    sampled.accs.clearRetainingCapacity();
    logged.accs.clearRetainingCapacity();
    try b.control.setSampleBreakpoint(0x8003);
    try testing.expectEqual(Stop{ .software_breakpoint = 0x8006 }, try runToStop(&b.control, 1_000));
    try testing.expectEqualSlices(u32, logged.accs.items, sampled.accs.items);
}

test "exception: illegal instruction stops in the trap handler, resume returns from it" {
    // Unassigned opcode, then ESTOP0 at the return address. 0x8100: IRET.
    var code: [0x101]u16 = @splat(0x7700);
    code[0] = 0xE5FF;
    code[1] = 0x7625;
    code[0x100] = 0x7602;
    var b = try Bench.init(&code);
    defer b.deinit();
    b.cpu.st1.vmap = false;
    try b.mem.write32(2 * cpu_mod.illegal_vector, 0x8100);
    b.control.setExceptions(.initOne(.illegal_instruction));
    try testing.expectEqual(Stop{ .exception = .illegal_instruction }, try runToStop(&b.control, 1_000));
    try testing.expectEqual(0x8100, b.cpu.pc);
    const resumed = try b.control.execute(.resume_run) orelse try runToStop(&b.control, 1_000);
    try testing.expectEqual(Stop{ .software_breakpoint = 0x8001 }, resumed);
}

test "exception: NMI stops in its handler, the NMI watchdog reset waits for resume" {
    var rig: @import("../test_rig.zig").Rig = undefined;
    try rig.init(testing.allocator, @embedFile("nmi_watchdog_elf"), .{ .arena = true });
    defer rig.deinit();
    const arena = rig.gpa;
    const cpu = &rig.cpu;
    const periph = &rig.periph;
    cpu.reset_controller = &periph.reset_controller;
    cpu.pie = &periph.pie;
    rig.startTime();
    try periph.connect(arena, &rig.bus);
    try rig.bus.begin(arena);
    var control: Control = .init(arena, testing.io, cpu);
    try control.attach();
    control.setExceptions(.initMany(&.{ .nmi, .watchdog_reset }));

    // Both NMIs of the example (vector 18), then the NMI watchdog reset.
    for (0..2) |_| {
        const stop = if (cpu.cycles == 0) try runToStop(&control, 2_000_000) else try control.execute(.resume_run) orelse try runToStop(&control, 2_000_000);
        try testing.expectEqual(Stop{ .exception = .nmi }, stop);
        try testing.expectEqual(18, cpu.int_vector);
        try testing.expectEqual(1, cpu.int_depth);
    }
    const reset_stop = try control.execute(.resume_run) orelse try runToStop(&control, 2_000_000);
    try testing.expectEqual(Stop{ .exception = .watchdog_reset }, reset_stop);
    const resets = periph.reset_controller.reset_count;
    try testing.expectEqual(.nmiwdrs, cpu.held_reset.?);
    // Resumed: the reset happens first.
    try testing.expectEqual(Stop.step, (try control.execute(.step)).?);
    try testing.expectEqual(resets + 1, periph.reset_controller.reset_count);
    try testing.expectEqual(null, cpu.held_reset);
}
