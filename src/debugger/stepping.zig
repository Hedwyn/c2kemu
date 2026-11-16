//! Source-level steps for the debugger: `next` (step over), `stepIn` and
//! `stepOut` by source line, from the line tables, the function list and the
//! unwinder of the program.
//!
//! A line step is a `control.Stepper`: before each instruction it tells the
//! run control to execute it, to run to an address (over a call, back out of
//! an interrupt or of a function without line information) or to stop. It
//! stops when execution reaches the start of another source line in the frame
//! it stepped in, or in a caller once that frame returned. Landing in the
//! middle of a line (back from a call, a jump into a line) keeps stepping to
//! the start of the next one, as GDB does. Frames are told apart by their
//! canonical frame address.
//!
//! `stepIn` enters functions called from the line when they have line
//! information, and stops past their prologue; others are run through.
//! Interrupts taken during a step are always run through.
//!
//! @date: 16.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const control_mod = @import("control.zig");
const program_mod = @import("program.zig");
const memory = @import("../memory.zig");
const unwind = @import("unwind.zig");
const Cpu = @import("../cpu.zig").Cpu;

const Control = control_mod.Control;
const Program = program_mod.Program;
const RunTo = control_mod.RunTo;
const StepAction = control_mod.StepAction;

pub const Kind = enum {
    /// Calls made by the line run without stopping.
    over,
    /// Stops in functions called by the line.
    into,
};

pub const LineStep = struct {
    program: *const Program,
    kind: Kind,
    /// Code of the line being left; null where there is no line information.
    block: ?program_mod.LineBlock,
    /// Frame being stepped in (`Program.frameAddress`).
    frame: i64,
    started: bool = false,
    /// No line information and no known caller: one instruction only.
    instruction_only: bool = false,
    /// The last instruction stepped was a call.
    stepped_call: bool = false,

    /// Step from the current state of `cpu`, stopped.
    pub fn init(program: *const Program, kind: Kind, cpu: *const Cpu) LineStep {
        return .{
            .program = program,
            .kind = kind,
            .block = program.lineAt(cpu.pc),
            .frame = program.frameAddress(cpu.pc, cpu.sp),
        };
    }

    /// `self` must stay valid until the CPU stops.
    pub fn stepper(self: *LineStep) control_mod.Stepper {
        return .{ .ctx = self, .next = nextAction };
    }

    fn nextAction(ctx: *anyopaque, control: *Control) StepAction {
        const self: *LineStep = @ptrCast(@alignCast(ctx));
        return self.next(control);
    }

    fn next(self: *LineStep, control: *Control) StepAction {
        const cpu = control.cpu;
        if (!self.started) {
            self.started = true;
            if (self.block == null) {
                // No line here: leave the function, then step to a line.
                if (callerOf(self.program, cpu)) |caller| return .{ .run_to = caller };
                self.instruction_only = true;
                return .step;
            }
            return self.stepInstruction(control);
        }
        if (self.instruction_only) return .stop;

        const frame = self.program.frameAddress(cpu.pc, cpu.sp);
        if (frame > self.frame) {
            // In a function called by the line, or an interrupt.
            if (self.kind == .into and self.stepped_call) {
                if (self.program.functionAt(cpu.pc)) |function| {
                    if (self.program.locate(function.low_pc) != null) {
                        const body = self.program.functionBreakpoint(function);
                        if (cpu.pc == function.low_pc and body != cpu.pc) return .{ .run_to = .{ .pc = @intCast(body) } };
                        return .stop;
                    }
                }
            }
            return .{ .run_to = callerOf(self.program, cpu) orelse control.stepOutTarget() };
        }
        // Back in a caller: its line is finished first.
        if (frame < self.frame) self.frame = frame;
        return self.arrived(control);
    }

    /// In the frame stepped in, at a new PC.
    fn arrived(self: *LineStep, control: *Control) StepAction {
        const pc = control.cpu.pc;
        if (self.block) |block| if (block.contains(pc)) return self.stepInstruction(control);
        const here = self.program.lineAt(pc) orelse return self.stepInstruction(control);
        if (here.starts_line) {
            const left = self.block orelse return .stop;
            if (here.line != left.line or here.source != left.source) return .stop;
        }
        // Middle of a line, or another block of the same line.
        self.block = here;
        return self.stepInstruction(control);
    }

    fn stepInstruction(self: *LineStep, control: *Control) StepAction {
        self.stepped_call = false;
        if (control.stepOverTarget()) |over| {
            if (self.kind == .over) return .{ .run_to = over };
            self.stepped_call = true;
        }
        return .step;
    }
};

/// `run_to` target leaving the current function: its return address in the
/// caller, from the unwinder (interrupt handlers included); from RPC when the
/// unwinder does not know the function.
pub fn stepOutTarget(program: *const Program, control: *Control) RunTo {
    return callerOf(program, control.cpu) orelse control.stepOutTarget();
}

/// Where the caller of the innermost frame resumes, with its stack pointer.
fn callerOf(program: *const Program, cpu: *const Cpu) ?RunTo {
    const unwinder = program.unwinder(cpu.pc, cpu.mem, readWord) orelse return null;
    var buffer: [1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const registers: unwind.Registers = .{ .pc = cpu.pc, .rpc = cpu.rpc, .sp = cpu.sp, .spa = cpu.st1.spa };
    const frames = unwinder.backtrace(fixed.allocator(), registers, 2) catch return null;
    if (frames.len < 2) return null;
    return .{ .pc = @intCast(frames[1].pc & 0x3F_FFFF), .max_sp = frames[1].sp };
}

fn readWord(context: *anyopaque, address: u32) ?u16 {
    const mem: *memory.Memory = @ptrCast(@alignCast(context));
    if (address >= memory.address_space_words) return null;
    return mem.peek16(@intCast(address)) catch null;
}
