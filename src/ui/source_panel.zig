//! Source view: read-only display of the firmware's C and assembly sources and
//! of its disassembly, where the run is shown and controlled (editing stays in
//! the user's editor, see "Open in editor"). It shows the stop location of the
//! selected frame, breakpoints set from the gutter, inline values of the stop
//! line and the value of the identifier under the pointer.
//!
//! Everything the debugger knows comes over DAP: stack frames (`stackTrace`),
//! file contents when the file is not readable locally (`source`), lines with
//! code (`breakpointLocations`), breakpoints (`setBreakpoints`,
//! `setInstructionBreakpoints`), disassembly (`disassemble`) and values
//! (`evaluate`, as the watch panel does). Colouring comes from `lexer.zig`;
//! only the visible lines are drawn.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const json = std.json;
const zgui = @import("zgui");
const debug_state = @import("debug_state.zig");
const flow_panel = @import("flow_panel.zig");
const postmortem_panel = @import("postmortem_panel.zig");
const lexer = @import("lexer.zig");
const model = @import("source_model.zig");
const session_mod = @import("session.zig");
const theme = @import("theme.zig");
const view_rule = @import("view_rule.zig");
const watch_model = @import("watch_model.zig");
const watch_panel = @import("watch_panel.zig");

const Session = session_mod.Session;
const palette = theme.palette;

/// Formatted text (the formatting widgets of zgui do not build with this Zig version).
fn say(paint: ?[4]f32, comptime format: []const u8, args: anytype) void {
    var buffer: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, format, args) catch buffer[0..];
    if (paint) |value| zgui.textUnformattedColored(value, text) else zgui.textUnformatted(text);
}

fn tip(comptime format: []const u8, args: anytype) void {
    if (zgui.beginTooltip()) {
        say(null, format, args);
        zgui.endTooltip();
    }
}

const max_file_bytes = 16 << 20;
const text_len = 96;
/// Instructions asked for around the stop address, and added by "more".
const listing_before = 40;
const listing_after = 120;
const max_inline_values = 8;
const call_stack_levels = 32;
const flow_entries = 256;

pub const Mode = enum { source, disassembly, mixed };

const Breakpoint = struct {
    line: u32,
    enabled: bool = true,
    condition: [text_len:0]u8 = std.mem.zeroes([text_len:0]u8),
    log_message: [text_len:0]u8 = std.mem.zeroes([text_len:0]u8),
    /// Hit condition (`N`, `>= N`, `% N`...).
    hit_condition: [text_len:0]u8 = std.mem.zeroes([text_len:0]u8),
    /// The debugger refused the line (no code) or moved it.
    verified: bool = true,

    fn conditionText(self: *const Breakpoint) []const u8 {
        return std.mem.sliceTo(&self.condition, 0);
    }

    fn logText(self: *const Breakpoint) []const u8 {
        return std.mem.sliceTo(&self.log_message, 0);
    }

    fn hitText(self: *const Breakpoint) []const u8 {
        return std.mem.sliceTo(&self.hit_condition, 0);
    }
};

/// Breakpoint on a function name.
const FunctionBreakpoint = struct {
    name: [text_len:0]u8 = std.mem.zeroes([text_len:0]u8),
    enabled: bool = true,
    condition: [text_len:0]u8 = std.mem.zeroes([text_len:0]u8),
    log_message: [text_len:0]u8 = std.mem.zeroes([text_len:0]u8),
    hit_condition: [text_len:0]u8 = std.mem.zeroes([text_len:0]u8),
    verified: bool = true,
};

/// Exception filters of the emulator (`setExceptionBreakpoints`).
const exception_filters = [_]struct { filter: []const u8, label: [:0]const u8 }{
    .{ .filter = "illegal_instruction", .label = "Illegal instruction" },
    .{ .filter = "nmi", .label = "NMI" },
    .{ .filter = "watchdog_reset", .label = "Watchdog reset" },
};

const File = struct {
    path: []u8,
    text: []u8 = &.{},
    lexed: ?lexer.Lexed = null,
    language: lexer.Language,
    /// Asked the debugger for the text (not readable here).
    loading: bool = false,
    failed: bool = false,
    /// Lines with code, once the debugger answered.
    code_lines: []u32 = &.{},
    code_known: bool = false,
    code_asked: bool = false,
    breakpoints: std.ArrayList(Breakpoint) = .empty,
    breakpoints_dirty: bool = false,
    /// Line of a run to cursor in progress, 0 when none.
    temporary_line: u32 = 0,
    /// Widest line, in columns.
    max_columns: usize = 0,

    fn deinit(self: *File, gpa: std.mem.Allocator) void {
        gpa.free(self.path);
        gpa.free(self.text);
        if (self.lexed) |*lexed| lexed.deinit(gpa);
        gpa.free(self.code_lines);
        self.breakpoints.deinit(gpa);
    }

    fn breakpointAt(self: *File, line: u32) ?*Breakpoint {
        for (self.breakpoints.items) |*breakpoint| if (breakpoint.line == line) return breakpoint;
        return null;
    }

    fn lineCount(self: *const File) usize {
        return if (self.lexed) |lexed| lexed.lineCount() else 0;
    }
};

const RequestKind = enum { stack, source_text, locations, breakpoints, listing, locate, hover, inline_value, instruction_breakpoints, function_breakpoints, exceptions, flow };

const Request = struct {
    kind: RequestKind,
    file: u32 = 0,
    stop: u32 = 0,
    frame: u32 = 0,
    /// `breakpoints`: line each breakpoint of the request had.
    lines: []u32 = &.{},
    /// `inline_value`: the expression asked for.
    word: [32]u8 = undefined,
    word_len: u8 = 0,
};

/// One row of the disassembly: an instruction, or the source line the following instructions belong to.
const Row = struct {
    address: u32 = 0,
    /// Instruction: words as hex and symbol starting here. Source line: its text (in `text`).
    bytes: []const u8 = "",
    symbol: []const u8 = "",
    text: []const u8 = "",
    /// Line of the listing's own lexed text, for instructions.
    lexed_line: u32 = 0,
    is_source: bool = false,
    path: []const u8 = "",
    line: u32 = 0,
};

const Hover = struct {
    word: [64:0]u8 = std.mem.zeroes([64:0]u8),
    stop: u32 = std.math.maxInt(u32),
    frame: u32 = 0,
    answered: bool = false,
    result: [128]u8 = undefined,
    result_len: u8 = 0,
    kind: [48]u8 = undefined,
    kind_len: u8 = 0,
};

const InlineValue = struct {
    name: [32]u8,
    name_len: u8,
    value: [48]u8,
    value_len: u8,
};

const Menu = struct {
    line: u32 = 0,
    address: u32 = 0,
    word: [64:0]u8 = std.mem.zeroes([64:0]u8),
};

pub const Panel = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Editor command (`$VISUAL` or `$EDITOR`), empty when unset.
    editor: []const u8,
    files: std.ArrayList(*File) = .empty,
    current: ?*File = null,
    mode: Mode = .source,
    follow: bool = true,
    history: model.History = .{},
    requests: std.AutoHashMapUnmanaged(u32, Request) = .empty,
    next_tag: u32 = 1,
    answers: std.ArrayList(session_mod.Answer) = .empty,

    /// Call stack and selected frame, shared with the other panels. Set by `bind`.
    state: *debug_state.State = undefined,
    /// `state.generation` last applied.
    frame_seen: u32 = 0,
    /// Stop the frames belong to, and the one last handled.
    frames_stop: u32 = std.math.maxInt(u32),
    stops_seen: u32 = std.math.maxInt(u32),
    run_seen: u64 = std.math.maxInt(u64),
    /// Held at `frames_stop`: the frames and the arrow are those of the current state.
    at_stop: bool = false,
    stop_reason: session_mod.StopReason = .other,
    /// Follow the stop once the file is shown.
    reveal_pending: bool = false,

    /// Line (0-based row) to bring into view, and whether to scroll even when it is visible.
    scroll_row: ?usize = null,
    scroll_force: bool = false,
    /// Hover and inline values.
    hover: Hover = .{},
    inline_values: std.ArrayList(InlineValue) = .empty,
    inline_stop: u32 = std.math.maxInt(u32),
    inline_pending: bool = false,

    // Disassembly.
    listing_arena: std.heap.ArenaAllocator,
    rows: []Row = &.{},
    listing_text: []u8 = &.{},
    listing_lexed: ?lexer.Lexed = null,
    listing_stop: u32 = std.math.maxInt(u32),
    listing_dirty: bool = false,
    listing_before: u32 = listing_before,
    listing_after: u32 = listing_after,
    /// Where the listing is centred; empty: the selected frame.
    listing_target: [text_len:0]u8 = std.mem.zeroes([text_len:0]u8),
    /// Control-flow history of the last stop, asked for once the panel is drawn.
    flow: std.ArrayList(flow_panel.Entry) = .empty,
    flow_stop: u32 = std.math.maxInt(u32),
    flow_wanted: bool = false,
    function_breakpoints: std.ArrayList(FunctionBreakpoint) = .empty,
    function_breakpoints_dirty: bool = false,
    function_input: [text_len:0]u8 = std.mem.zeroes([text_len:0]u8),
    /// Exceptions to stop on, in the order of `exception_filters`.
    exceptions: [exception_filters.len]bool = .{ true, false, false },
    exceptions_dirty: bool = true,
    instruction_breakpoints: std.ArrayList(u32) = .empty,
    instruction_breakpoints_dirty: bool = false,
    temporary_address: ?u32 = null,

    // Inputs.
    goto_input: [text_len:0]u8 = std.mem.zeroes([text_len:0]u8),
    find_input: [text_len:0]u8 = std.mem.zeroes([text_len:0]u8),
    find_focus: bool = false,
    find_line: ?usize = null,
    menu: Menu = .{},
    message: [96]u8 = undefined,
    message_len: u8 = 0,

    /// Shares the call stack state; call before the first `pump`.
    pub fn bind(self: *Panel, state: *debug_state.State) void {
        self.state = state;
    }

    pub fn init(gpa: std.mem.Allocator, io: std.Io, editor: []const u8) Panel {
        return .{ .gpa = gpa, .io = io, .editor = editor, .listing_arena = .init(gpa) };
    }

    pub fn deinit(self: *Panel) void {
        for (self.files.items) |file| {
            file.deinit(self.gpa);
            self.gpa.destroy(file);
        }
        self.files.deinit(self.gpa);
        self.freeRequests();
        self.requests.deinit(self.gpa);
        self.answers.deinit(self.gpa);
        self.inline_values.deinit(self.gpa);
        self.clearListing();
        self.listing_arena.deinit();
        self.instruction_breakpoints.deinit(self.gpa);
        self.function_breakpoints.deinit(self.gpa);
        flow_panel.freeEntries(self.gpa, &self.flow);
        self.flow.deinit(self.gpa);
    }

    // Files.

    fn fileIndex(self: *Panel, file: *File) u32 {
        for (self.files.items, 0..) |known, index| if (known == file) return @intCast(index);
        return 0;
    }

    /// The file at `path`, read when it is not known yet. Null when it cannot be created.
    fn fileFor(self: *Panel, session: ?*Session, path: []const u8) ?*File {
        for (self.files.items) |file| if (std.mem.eql(u8, file.path, path)) return file;
        const file = self.gpa.create(File) catch return null;
        const copy = self.gpa.dupe(u8, path) catch {
            self.gpa.destroy(file);
            return null;
        };
        file.* = .{ .path = copy, .language = lexer.languageOf(path) };
        self.files.append(self.gpa, file) catch {
            file.deinit(self.gpa);
            self.gpa.destroy(file);
            return null;
        };
        const content = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(max_file_bytes)) catch null;
        if (content) |text| {
            self.setText(file, text);
        } else if (session) |active| {
            // Not readable here (the debugger may be on another machine): ask it.
            file.loading = true;
            const tag = self.track(.{ .kind = .source_text, .file = self.fileIndex(file) });
            active.call("source", .{ .source = .{ .path = path } }, tag);
        } else file.failed = true;
        return file;
    }

    fn setText(self: *Panel, file: *File, text: []u8) void {
        self.gpa.free(file.text);
        if (file.lexed) |*old| old.deinit(self.gpa);
        file.text = text;
        file.loading = false;
        file.lexed = lexer.lex(self.gpa, text, file.language) catch {
            file.failed = true;
            return;
        };
        var widest: usize = 0;
        for (0..file.lexed.?.lineCount()) |line| {
            widest = @max(widest, model.visualEnd(0, file.lexed.?.lineText(text, line)));
        }
        file.max_columns = widest;
    }

    fn track(self: *Panel, request: Request) u32 {
        const tag = session_mod.source_tag | (self.next_tag & ~session_mod.source_tag);
        self.next_tag +%= 1;
        self.requests.put(self.gpa, tag, request) catch {};
        return tag;
    }

    fn freeRequests(self: *Panel) void {
        var iterator = self.requests.valueIterator();
        while (iterator.next()) |request| self.gpa.free(request.lines);
        self.requests.clearRetainingCapacity();
    }

    // Navigation.

    /// Shows `line` (1-based) of `path`.
    pub fn navigate(self: *Panel, session: ?*Session, path: []const u8, line: u32, remember: bool) void {
        const file = self.fileFor(session, path) orelse return;
        self.current = file;
        self.scroll_row = if (line > 0) line - 1 else 0;
        self.scroll_force = remember;
        if (remember) self.history.visit(.{ .path = file.path, .line = line });
        if (self.mode == .disassembly) self.mode = .source;
    }

    fn goBack(self: *Panel, session: *Session, forward: bool) void {
        const entry = (if (forward) self.history.forward() else self.history.back()) orelse return;
        self.navigate(session, entry.path, entry.line, false);
        self.scroll_force = true;
    }

    fn currentLine(self: *Panel) ?u32 {
        const file = self.current orelse return null;
        if (self.state.selected < self.state.frames.items.len and self.at_stop) {
            const frame = self.state.frames.items[self.state.selected];
            if (std.mem.eql(u8, frame.path, file.path)) return frame.line;
        }
        return null;
    }

    fn goTo(self: *Panel, session: *Session, text: []const u8) void {
        const trimmed = std.mem.trim(u8, text, " \t");
        if (trimmed.len == 0) return;
        if (self.mode == .source) {
            if (std.fmt.parseInt(u32, trimmed, 10)) |line| {
                if (self.current) |file| self.navigate(session, file.path, line, true);
                return;
            } else |_| {}
            self.locate(session, trimmed);
        } else {
            // Disassembly: an address or a symbol, resolved by the debugger.
            const size = @min(trimmed.len, self.listing_target.len);
            @memset(&self.listing_target, 0);
            @memcpy(self.listing_target[0..size], trimmed[0..size]);
            self.listing_dirty = true;
        }
    }

    fn locateAddress(self: *Panel, session: *Session, address: []const u8) void {
        const tag = self.track(.{ .kind = .locate });
        session.call("c2k/locate", .{ .address = address }, tag);
    }

    fn locate(self: *Panel, session: *Session, name: []const u8) void {
        const tag = self.track(.{ .kind = .locate });
        session.call("c2k/locate", .{ .name = name }, tag);
    }

    // Breakpoints.

    /// Sets or removes the breakpoint on `line` (1-based) of `file`.
    fn toggleBreakpoint(self: *Panel, file: *File, line: u32) void {
        for (file.breakpoints.items, 0..) |breakpoint, index| {
            if (breakpoint.line == line) {
                _ = file.breakpoints.orderedRemove(index);
                file.breakpoints_dirty = true;
                return;
            }
        }
        file.breakpoints.append(self.gpa, .{ .line = line }) catch return;
        file.breakpoints_dirty = true;
    }

    /// Breakpoint on `line` of the file at `path` (command line `--break`).
    pub fn addBreakpoint(self: *Panel, path: []const u8, line: u32) void {
        const file = self.fileFor(null, path) orelse return;
        if (file.breakpointAt(line) == null) self.toggleBreakpoint(file, line);
        if (self.current == null) self.navigate(null, path, line, true);
    }

    fn toggleInstructionBreakpoint(self: *Panel, address: u32) void {
        for (self.instruction_breakpoints.items, 0..) |known, index| {
            if (known == address) {
                _ = self.instruction_breakpoints.orderedRemove(index);
                self.instruction_breakpoints_dirty = true;
                return;
            }
        }
        self.instruction_breakpoints.append(self.gpa, address) catch return;
        self.instruction_breakpoints_dirty = true;
    }

    fn syncBreakpoints(self: *Panel, session: *Session) void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Item = struct { line: u32, condition: ?[]const u8 = null, hitCondition: ?[]const u8 = null, logMessage: ?[]const u8 = null };
        for (self.files.items) |file| {
            if (!file.breakpoints_dirty) continue;
            file.breakpoints_dirty = false;
            var items: std.ArrayList(Item) = .empty;
            var lines: std.ArrayList(u32) = .empty;
            for (file.breakpoints.items) |*breakpoint| {
                if (!breakpoint.enabled) continue;
                const condition = breakpoint.conditionText();
                const log_text = breakpoint.logText();
                const hit_text = breakpoint.hitText();
                items.append(arena, .{
                    .line = breakpoint.line,
                    .condition = if (condition.len > 0) condition else null,
                    .hitCondition = if (hit_text.len > 0) hit_text else null,
                    .logMessage = if (log_text.len > 0) log_text else null,
                }) catch return;
                lines.append(self.gpa, breakpoint.line) catch return;
            }
            if (file.temporary_line != 0) {
                items.append(arena, .{ .line = file.temporary_line }) catch return;
                lines.append(self.gpa, 0) catch return;
            }
            const tag = self.track(.{ .kind = .breakpoints, .file = self.fileIndex(file), .lines = lines.toOwnedSlice(self.gpa) catch return });
            session.call("setBreakpoints", .{ .source = .{ .path = file.path }, .breakpoints = items.items }, tag);
        }
        if (self.function_breakpoints_dirty) {
            self.function_breakpoints_dirty = false;
            const Function = struct { name: []const u8, condition: ?[]const u8 = null, hitCondition: ?[]const u8 = null, logMessage: ?[]const u8 = null };
            var functions: std.ArrayList(Function) = .empty;
            for (self.function_breakpoints.items) |*function| {
                const name = std.mem.sliceTo(&function.name, 0);
                if (!function.enabled or name.len == 0) continue;
                const condition = std.mem.sliceTo(&function.condition, 0);
                const hit_text = std.mem.sliceTo(&function.hit_condition, 0);
                const log_text = std.mem.sliceTo(&function.log_message, 0);
                functions.append(arena, .{
                    .name = name,
                    .condition = if (condition.len > 0) condition else null,
                    .hitCondition = if (hit_text.len > 0) hit_text else null,
                    .logMessage = if (log_text.len > 0) log_text else null,
                }) catch return;
            }
            const tag = self.track(.{ .kind = .function_breakpoints });
            session.call("setFunctionBreakpoints", .{ .breakpoints = functions.items }, tag);
        }
        if (self.exceptions_dirty) {
            self.exceptions_dirty = false;
            var filters: std.ArrayList([]const u8) = .empty;
            for (exception_filters, self.exceptions) |entry, on| if (on) filters.append(arena, entry.filter) catch return;
            const tag = self.track(.{ .kind = .exceptions });
            session.call("setExceptionBreakpoints", .{ .filters = filters.items }, tag);
        }
        if (self.instruction_breakpoints_dirty) {
            self.instruction_breakpoints_dirty = false;
            const Reference = struct { instructionReference: []const u8 };
            var references: std.ArrayList(Reference) = .empty;
            for (self.instruction_breakpoints.items) |address| {
                const text = std.fmt.allocPrint(arena, "0x{x:0>6}", .{address}) catch return;
                references.append(arena, .{ .instructionReference = text }) catch return;
            }
            if (self.temporary_address) |address| {
                const text = std.fmt.allocPrint(arena, "0x{x:0>6}", .{address}) catch return;
                references.append(arena, .{ .instructionReference = text }) catch return;
            }
            const tag = self.track(.{ .kind = .instruction_breakpoints });
            session.call("setInstructionBreakpoints", .{ .breakpoints = references.items }, tag);
        }
    }

    fn runToLine(self: *Panel, session: *Session, file: *File, line: u32) void {
        file.temporary_line = line;
        file.breakpoints_dirty = true;
        self.syncBreakpoints(session);
        session.command(.run);
    }

    fn runToAddress(self: *Panel, session: *Session, address: u32) void {
        self.temporary_address = address;
        self.instruction_breakpoints_dirty = true;
        self.syncBreakpoints(session);
        session.command(.run);
    }

    /// A stop ends a run to cursor: its breakpoint goes.
    fn clearTemporary(self: *Panel) void {
        for (self.files.items) |file| {
            if (file.temporary_line == 0) continue;
            file.temporary_line = 0;
            file.breakpoints_dirty = true;
        }
        if (self.temporary_address != null) {
            self.temporary_address = null;
            self.instruction_breakpoints_dirty = true;
        }
    }

    // Frames.

    fn setMessage(self: *Panel, text: []const u8) void {
        const size = @min(text.len, self.message.len);
        @memcpy(self.message[0..size], text[0..size]);
        self.message_len = @intCast(size);
    }

    fn applyStack(self: *Panel, session: *Session, body: []const u8) void {
        const parsed = json.parseFromSlice(json.Value, self.gpa, body, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const list = parsed.value.object.get("stackFrames") orelse return;
        if (list != .array) return;
        self.state.clear();
        for (list.array.items) |item| {
            if (item != .object) continue;
            const object = item.object;
            var path: []const u8 = "";
            if (object.get("source")) |source| if (source == .object) {
                path = watch_model.textOf(source.object, "path");
            };
            const reference = watch_model.textOf(object, "instructionPointerReference");
            const line: u32 = if (object.get("line")) |value| (if (value == .integer and value.integer > 0) @intCast(value.integer) else 0) else 0;
            const frame: debug_state.Frame = .{
                .name = self.gpa.dupe(u8, watch_model.textOf(object, "name")) catch continue,
                .path = self.gpa.dupe(u8, path) catch continue,
                .line = line,
                .reference = self.gpa.dupe(u8, reference) catch continue,
                .address = std.fmt.parseInt(u32, if (std.mem.startsWith(u8, reference, "0x")) reference[2..] else reference, 16) catch 0,
            };
            self.state.frames.append(self.gpa, frame) catch continue;
        }
        self.showFrame(session, 0);
    }

    fn showFrame(self: *Panel, session: *Session, index: usize) void {
        if (index >= self.state.frames.items.len) return;
        self.state.select(index);
        self.frame_seen = self.state.generation;
        const frame = self.state.frames.items[index];
        self.inline_values.clearRetainingCapacity();
        self.hover.stop = std.math.maxInt(u32);
        if (frame.path.len > 0 and self.followTarget()) {
            self.navigate(session, frame.path, frame.line, false);
            self.scroll_force = false;
            self.reveal_pending = true;
        }
        self.inline_pending = true;
        self.listing_dirty = true;
        @memset(&self.listing_target, 0);
    }

    fn followTarget(self: *Panel) bool {
        return self.follow or self.current == null;
    }

    // Values.

    fn requestInline(self: *Panel, session: *Session) void {
        self.inline_pending = false;
        const file = self.current orelse return;
        if (!self.at_stop or self.state.selected >= self.state.frames.items.len) return;
        const frame = self.state.frames.items[self.state.selected];
        if (!std.mem.eql(u8, frame.path, file.path) or frame.line == 0) return;
        const lexed = file.lexed orelse return;
        if (frame.line > lexed.lineCount()) return;
        const line = frame.line - 1;
        var words: [max_inline_values][]const u8 = undefined;
        const count = model.lineVariables(lexed.lineText(file.text, line), lexed.tokensOf(line), &words);
        self.inline_stop = self.frames_stop;
        for (words[0..count]) |word| {
            var request: Request = .{ .kind = .inline_value, .stop = self.frames_stop, .frame = @intCast(self.state.selected) };
            request.word_len = @intCast(@min(word.len, request.word.len));
            @memcpy(request.word[0..request.word_len], word[0..request.word_len]);
            const tag = self.track(request);
            session.call("evaluate", .{ .expression = word, .frameId = self.state.selected + 1, .context = "watch" }, tag);
        }
    }

    fn requestHover(self: *Panel, session: *Session, word: []const u8) void {
        if (!self.at_stop or word.len >= self.hover.word.len) return;
        if (self.hover.stop == self.frames_stop and self.hover.frame == self.state.selected and std.mem.eql(u8, std.mem.sliceTo(&self.hover.word, 0), word)) return;
        @memset(&self.hover.word, 0);
        @memcpy(self.hover.word[0..word.len], word);
        self.hover.stop = self.frames_stop;
        self.hover.frame = @intCast(self.state.selected);
        self.hover.answered = false;
        const tag = self.track(.{ .kind = .hover, .stop = self.frames_stop, .frame = @intCast(self.state.selected) });
        session.call("evaluate", .{ .expression = word, .frameId = self.state.selected + 1, .context = "hover" }, tag);
    }

    // Listing.

    fn clearListing(self: *Panel) void {
        if (self.listing_lexed) |*lexed| lexed.deinit(self.gpa);
        self.listing_lexed = null;
        self.gpa.free(self.listing_text);
        self.listing_text = &.{};
        _ = self.listing_arena.reset(.retain_capacity);
        self.rows = &.{};
    }

    fn requestListing(self: *Panel, session: *Session) void {
        self.listing_dirty = false;
        if (self.mode == .source) return;
        const target = std.mem.sliceTo(&self.listing_target, 0);
        const reference = if (target.len > 0) target else if (self.state.selected < self.state.frames.items.len) self.state.frames.items[self.state.selected].reference else return;
        if (reference.len == 0) return;
        self.listing_stop = self.frames_stop;
        const tag = self.track(.{ .kind = .listing, .stop = self.frames_stop, .frame = @intCast(self.state.selected) });
        session.call("disassemble", .{
            .memoryReference = reference,
            .instructionOffset = -@as(i64, self.listing_before),
            .instructionCount = self.listing_before + self.listing_after,
        }, tag);
    }

    fn applyListing(self: *Panel, session: *Session, body: []const u8) void {
        const parsed = json.parseFromSlice(json.Value, self.gpa, body, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const list = parsed.value.object.get("instructions") orelse return;
        if (list != .array) return;
        self.clearListing();
        const arena = self.listing_arena.allocator();
        var rows: std.ArrayList(Row) = .empty;
        var text: std.Io.Writer.Allocating = .init(self.gpa);
        defer text.deinit();
        var instruction_lines: u32 = 0;
        var last_path: []const u8 = "";
        var last_line: u32 = 0;
        const frame_address: ?u32 = if (self.state.selected < self.state.frames.items.len) self.state.frames.items[self.state.selected].address else null;
        self.scroll_row = null;
        for (list.array.items) |item| {
            if (item != .object) continue;
            const object = item.object;
            const address_text = watch_model.textOf(object, "address");
            const address = std.fmt.parseInt(u32, if (std.mem.startsWith(u8, address_text, "0x")) address_text[2..] else address_text, 16) catch 0;
            var path: []const u8 = "";
            if (object.get("location")) |location| if (location == .object) {
                path = watch_model.textOf(location.object, "path");
            };
            const line: u32 = if (object.get("line")) |value| (if (value == .integer and value.integer > 0) @intCast(value.integer) else 0) else 0;
            if (self.mode == .mixed and line != 0 and (line != last_line or !std.mem.eql(u8, path, last_path))) {
                var source_text: []const u8 = "";
                if (self.fileFor(session, path)) |file| if (file.lexed) |lexed| {
                    if (line <= lexed.lineCount()) source_text = std.mem.trim(u8, lexed.lineText(file.text, line - 1), " \t");
                };
                const copy_path = arena.dupe(u8, path) catch return;
                rows.append(arena, .{ .is_source = true, .path = copy_path, .line = line, .text = arena.dupe(u8, source_text) catch return }) catch return;
                last_line = line;
                last_path = copy_path;
            }
            if (frame_address) |at| {
                if (address == at and self.scroll_row == null) self.scroll_row = rows.items.len;
            }
            text.writer.print("\t{s}\n", .{watch_model.textOf(object, "instruction")}) catch return;
            rows.append(arena, .{
                .address = address,
                .bytes = arena.dupe(u8, watch_model.textOf(object, "instructionBytes")) catch return,
                .symbol = arena.dupe(u8, watch_model.textOf(object, "symbol")) catch return,
                .lexed_line = instruction_lines,
            }) catch return;
            instruction_lines += 1;
        }
        self.rows = rows.items;
        self.listing_text = text.toOwnedSlice() catch return;
        self.listing_lexed = lexer.lex(self.gpa, self.listing_text, .assembly) catch null;
        self.scroll_force = true;
    }

    // Answers.

    /// Once per frame, whether or not the panel is shown: answers, a new stop, breakpoints to send.
    pub fn pump(self: *Panel, session: *Session, snapshot: *const session_mod.Snapshot) void {
        self.answers.clearRetainingCapacity();
        session.takeAnswers(&self.answers, .source);
        defer for (self.answers.items) |reply| session.freeAnswer(reply);
        var run: u64 = 0;
        {
            session.data.lock();
            defer session.data.unlock();
            run = session.data.run_generation;
        }
        if (run != self.run_seen) {
            // A new run knows nothing of the breakpoints and lines of the previous one.
            self.run_seen = run;
            self.state.clear();
            self.at_stop = false;
            self.stops_seen = std.math.maxInt(u32);
            for (self.files.items) |file| {
                file.breakpoints_dirty = file.breakpoints.items.len > 0 or file.temporary_line != 0;
                file.code_asked = false;
                file.code_known = false;
            }
            self.instruction_breakpoints_dirty = self.instruction_breakpoints.items.len > 0;
            self.function_breakpoints_dirty = self.function_breakpoints.items.len > 0;
            self.exceptions_dirty = true;
            flow_panel.freeEntries(self.gpa, &self.flow);
            self.flow_stop = std.math.maxInt(u32);
            self.freeRequests();
        }
        const linked = snapshot.state == .held or snapshot.state == .running;
        if (!linked) {
            self.at_stop = false;
            return;
        }
        if (snapshot.state == .running) self.at_stop = false;
        for (self.answers.items) |reply| self.handle(session, reply);
        // Frame picked in another panel.
        if (self.state.generation != self.frame_seen) self.showFrame(session, self.state.selected);

        if (snapshot.state == .held and snapshot.stops != self.stops_seen) {
            self.stops_seen = snapshot.stops;
            self.frames_stop = snapshot.stops;
            self.stop_reason = snapshot.stop_reason;
            self.at_stop = true;
            self.clearTemporary();
            self.inline_values.clearRetainingCapacity();
            const tag = self.track(.{ .kind = .stack, .stop = snapshot.stops });
            session.call("stackTrace", .{ .threadId = 1, .startFrame = 0, .levels = call_stack_levels }, tag);
        }
        if (snapshot.state == .held and self.flow_wanted and self.flow_stop != snapshot.stops) {
            self.flow_stop = snapshot.stops;
            const tag = self.track(.{ .kind = .flow, .stop = snapshot.stops });
            session.call("c2k/controlFlowHistory", .{ .count = flow_entries }, tag);
        }
        // Files shown or opened: their lines with code, once.
        if (self.current) |file| if (!file.code_asked) {
            file.code_asked = true;
            const tag = self.track(.{ .kind = .locations, .file = self.fileIndex(file) });
            session.call("breakpointLocations", .{ .source = .{ .path = file.path }, .line = 1 }, tag);
        };
        if (self.inline_pending and self.current != null and self.current.?.lexed != null) self.requestInline(session);
        if (self.listing_dirty and self.mode != .source) self.requestListing(session);
        self.syncBreakpoints(session);
    }

    fn handle(self: *Panel, session: *Session, reply: session_mod.Answer) void {
        const request = (self.requests.fetchRemove(reply.tag) orelse return).value;
        defer self.gpa.free(request.lines);
        switch (request.kind) {
            .stack => if (reply.ok and request.stop == self.frames_stop) self.applyStack(session, reply.text),
            .source_text => {
                if (request.file >= self.files.items.len) return;
                const file = self.files.items[request.file];
                file.loading = false;
                file.failed = true;
                if (!reply.ok) return;
                const parsed = json.parseFromSlice(json.Value, self.gpa, reply.text, .{}) catch return;
                defer parsed.deinit();
                if (parsed.value != .object) return;
                const content = self.gpa.dupe(u8, watch_model.textOf(parsed.value.object, "content")) catch return;
                file.failed = false;
                self.setText(file, content);
                self.inline_pending = true;
            },
            .locations => {
                if (request.file >= self.files.items.len or !reply.ok) return;
                const file = self.files.items[request.file];
                const parsed = json.parseFromSlice(json.Value, self.gpa, reply.text, .{}) catch return;
                defer parsed.deinit();
                if (parsed.value != .object) return;
                const list = parsed.value.object.get("breakpoints") orelse return;
                if (list != .array) return;
                var lines: std.ArrayList(u32) = .empty;
                for (list.array.items) |item| {
                    if (item != .object) continue;
                    const line = watch_model.countOf(item.object, "line");
                    if (line != 0) lines.append(self.gpa, line) catch {};
                }
                self.gpa.free(file.code_lines);
                file.code_lines = lines.toOwnedSlice(self.gpa) catch &.{};
                file.code_known = file.code_lines.len > 0;
            },
            .breakpoints => {
                if (request.file >= self.files.items.len or !reply.ok) return;
                const file = self.files.items[request.file];
                const parsed = json.parseFromSlice(json.Value, self.gpa, reply.text, .{}) catch return;
                defer parsed.deinit();
                if (parsed.value != .object) return;
                const list = parsed.value.object.get("breakpoints") orelse return;
                if (list != .array) return;
                // Results come in the order of the request; the line of a breakpoint without code moves to the
                // next one with code, or is refused.
                for (list.array.items, request.lines) |item, asked| {
                    if (item != .object or asked == 0) continue;
                    const breakpoint = file.breakpointAt(asked) orelse continue;
                    const verified = if (item.object.get("verified")) |value| value == .bool and value.bool else false;
                    breakpoint.verified = verified;
                }
            },
            .listing => if (reply.ok and request.stop == self.frames_stop) self.applyListing(session, reply.text),
            .locate => {
                if (!reply.ok) return self.setMessage(reply.text);
                const parsed = json.parseFromSlice(json.Value, self.gpa, reply.text, .{}) catch return;
                defer parsed.deinit();
                if (parsed.value != .object) return;
                const source = parsed.value.object.get("source") orelse return;
                if (source != .object) return;
                self.navigate(session, watch_model.textOf(source.object, "path"), watch_model.countOf(parsed.value.object, "line"), true);
            },
            .hover => {
                if (request.stop != self.frames_stop or request.frame != self.hover.frame) return;
                self.hover.answered = reply.ok;
                if (reply.ok) self.fillValue(reply.text, &self.hover.result, &self.hover.result_len, &self.hover.kind, &self.hover.kind_len);
            },
            .inline_value => {
                if (!reply.ok or request.stop != self.frames_stop or request.frame != self.state.selected) return;
                var value: InlineValue = undefined;
                var unused: [48]u8 = undefined;
                var unused_len: u8 = 0;
                self.fillValue(reply.text, &value.value, &value.value_len, &unused, &unused_len);
                @memcpy(value.name[0..request.word_len], request.word[0..request.word_len]);
                value.name_len = request.word_len;
                self.inline_values.append(self.gpa, value) catch {};
            },
            .instruction_breakpoints, .function_breakpoints, .exceptions => {},
            .flow => if (reply.ok and request.stop == self.flow_stop) flow_panel.parse(self.gpa, reply.text, &self.flow),
        }
    }

    /// `result` and `type` of an `evaluate` body, the value formatted as the watch panel does.
    fn fillValue(self: *Panel, body: []const u8, result: []u8, result_len: *u8, kind: []u8, kind_len: *u8) void {
        const parsed = json.parseFromSlice(json.Value, self.gpa, body, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const rule: view_rule.ViewRule = .{};
        const shown = watch_model.formatValue(result, watch_model.textOf(parsed.value.object, "result"), &rule);
        if (shown.ptr != result.ptr) @memcpy(result[0..@min(shown.len, result.len)], shown[0..@min(shown.len, result.len)]);
        result_len.* = @intCast(@min(shown.len, result.len));
        const type_text = watch_model.textOf(parsed.value.object, "type");
        const size = @min(type_text.len, kind.len);
        @memcpy(kind[0..size], type_text[0..size]);
        kind_len.* = @intCast(size);
    }

    // Drawing.

    const Colors = struct {
        text: u32,
        dim: u32,
        gutter: u32,
        current_line: u32,
        found_line: u32,
        accent: u32,
        fault: u32,
        info: u32,
        breakpoint: u32,
        log_point: u32,
        conditional: u32,
        tokens: [std.enums.values(lexer.Kind).len]u32,
    };

    fn color(c: [4]f32) u32 {
        return zgui.colorConvertFloat4ToU32(c);
    }

    fn colors() Colors {
        var result: Colors = .{
            .text = color(palette.text),
            .dim = color(palette.text_dim),
            .gutter = color(palette.text_disabled),
            .current_line = color(palette.accent_soft),
            .found_line = color(.{ 0.49, 0.64, 0.94, 0.18 }),
            .accent = color(palette.accent),
            .fault = color(palette.fault),
            .info = color(palette.info),
            .breakpoint = color(palette.fault),
            .log_point = color(palette.info),
            .conditional = color(palette.accent),
            .tokens = undefined,
        };
        const table = [_]struct { lexer.Kind, [4]f32 }{
            .{ .keyword, .{ 1.0, 0.65, 0.14, 1 } },
            .{ .type_name, .{ 0.49, 0.64, 0.94, 1 } },
            .{ .extension, .{ 0.78, 0.57, 0.92, 1 } },
            .{ .intrinsic, .{ 0.36, 0.81, 0.90, 1 } },
            .{ .number, .{ 0.97, 0.55, 0.42, 1 } },
            .{ .string, .{ 0.62, 0.81, 0.42, 1 } },
            .{ .comment, .{ 0.42, 0.45, 0.52, 1 } },
            .{ .preprocessor, .{ 0.94, 0.44, 0.47, 1 } },
            .{ .instruction, .{ 0.49, 0.64, 0.94, 1 } },
            .{ .register, .{ 1.0, 0.80, 0.42, 1 } },
            .{ .directive, .{ 0.78, 0.57, 0.92, 1 } },
            .{ .label, .{ 1.0, 0.65, 0.14, 1 } },
            .{ .identifier, palette.text },
        };
        for (table) |entry| result.tokens[@intFromEnum(entry[0])] = color(entry[1]);
        return result;
    }

    pub fn draw(self: *Panel, session: *Session, snapshot: *const session_mod.Snapshot, watches: *watch_panel.Watches) void {
        const linked = session.active();
        self.drawToolbar(session, linked);
        if (self.message_len != 0) {
            zgui.sameLine(.{});
            say(palette.fault, "{s}", .{self.message[0..self.message_len]});
        }
        zgui.separator();
        _ = snapshot;
        if (self.mode == .source) self.drawSource(session, watches) else self.drawListing(session, watches);
        self.drawMenus(session, watches);
    }

    fn drawToolbar(self: *Panel, session: *Session, linked: bool) void {
        zgui.setNextItemWidth(100);
        const labels = [_][:0]const u8{ "Source", "Disassembly", "Interleaved" };
        if (zgui.beginCombo("##mode", .{ .preview_value = labels[@intFromEnum(self.mode)] })) {
            for (labels, 0..) |label, index| {
                if (zgui.selectable(label, .{ .selected = index == @intFromEnum(self.mode) })) {
                    self.mode = @enumFromInt(index);
                    self.listing_dirty = true;
                    self.clearListing();
                }
            }
            zgui.endCombo();
        }
        zgui.sameLine(.{});
        _ = zgui.checkbox("Follow", .{ .v = &self.follow });
        if (zgui.isItemHovered(.{})) tip("Show the stop location at each stop", .{});
        zgui.sameLine(.{});
        if (self.state.frames.items.len > 0) {
            zgui.setNextItemWidth(150);
            const selected = self.state.frames.items[@min(self.state.selected, self.state.frames.items.len - 1)];
            var preview: [96:0]u8 = undefined;
            const preview_text = std.fmt.bufPrintSentinel(&preview, "#{d} {s}", .{ self.state.selected, selected.name }, 0) catch "";
            if (zgui.beginCombo("##frame", .{ .preview_value = preview_text })) {
                for (self.state.frames.items, 0..) |frame, index| {
                    var label: [160:0]u8 = undefined;
                    const text = std.fmt.bufPrintSentinel(&label, "#{d} {s}##frame{d}", .{ index, frame.name, index }, 0) catch continue;
                    if (zgui.selectable(text, .{ .selected = index == self.state.selected })) self.showFrame(session, index);
                }
                zgui.endCombo();
            }
            zgui.sameLine(.{});
        }
        zgui.beginDisabled(.{ .disabled = !self.history.canGoBack() });
        if (zgui.button("<", .{})) self.goBack(session, false);
        zgui.endDisabled();
        zgui.sameLine(.{});
        zgui.beginDisabled(.{ .disabled = !self.history.canGoForward() });
        if (zgui.button(">", .{})) self.goBack(session, true);
        zgui.endDisabled();
        zgui.sameLine(.{});
        zgui.beginDisabled(.{ .disabled = self.current == null or self.editor.len == 0 });
        if (zgui.button("Editor", .{})) self.openInEditor(self.current.?.path, self.topLine());
        zgui.endDisabled();
        if (zgui.isItemHovered(.{ .allow_when_disabled = true })) tip("Open the file in $VISUAL / $EDITOR at the stop line", .{});

        zgui.setNextItemWidth(140);
        if (zgui.inputTextWithHint("##goto", .{ .hint = if (self.mode == .source) "line or function" else "address or symbol", .buf = self.goto_input[0..], .flags = .{ .enter_returns_true = true } })) {
            if (linked or self.mode == .source) self.goTo(session, std.mem.sliceTo(&self.goto_input, 0));
        }
        zgui.sameLine(.{});
        zgui.setNextItemWidth(160);
        if (self.find_focus) {
            zgui.setKeyboardFocusHere(0);
            self.find_focus = false;
        }
        var searched = false;
        if (zgui.inputTextWithHint("##find", .{ .hint = "find in file (Ctrl+F)", .buf = self.find_input[0..], .flags = .{ .enter_returns_true = true } })) searched = true;
        zgui.sameLine(.{});
        if (zgui.button("Next", .{})) searched = true;
        zgui.sameLine(.{});
        const previous = zgui.button("Prev", .{});
        if (self.mode == .source and (searched or previous)) self.findNext(previous);
        if (zgui.isKeyDown(.left_ctrl) and zgui.isKeyPressed(.f, false) and zgui.isWindowFocused(.{ .child_windows = true })) self.find_focus = true;
        if (zgui.isKeyDown(.left_alt) and zgui.isWindowFocused(.{ .child_windows = true })) {
            if (zgui.isKeyPressed(.left_arrow, false)) self.goBack(session, false);
            if (zgui.isKeyPressed(.right_arrow, false)) self.goBack(session, true);
        }
    }

    fn topLine(self: *Panel) u32 {
        return self.currentLine() orelse 1;
    }

    fn findNext(self: *Panel, backwards: bool) void {
        const file = self.current orelse return;
        const lexed = file.lexed orelse return;
        const from = self.find_line orelse (if (self.currentLine()) |line| line - 1 else 0);
        const found = model.findLine(file.text, lexed, std.mem.sliceTo(&self.find_input, 0), from, backwards) orelse {
            self.find_line = null;
            return self.setMessage("not found");
        };
        self.message_len = 0;
        self.find_line = found;
        self.scroll_row = found;
        self.scroll_force = true;
    }

    fn openInEditor(self: *Panel, path: []const u8, line: u32) void {
        if (self.editor.len == 0) return;
        var line_text: [16]u8 = undefined;
        const argument = std.fmt.bufPrint(&line_text, "+{d}", .{line}) catch return;
        _ = std.process.spawn(self.io, .{
            .argv = &.{ self.editor, argument, path },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch self.setMessage("cannot start the editor");
    }

    const Geometry = struct {
        advance: f32,
        line_height: f32,
        gutter: f32,
    };

    fn geometry(digits: usize) Geometry {
        const advance = zgui.calcTextSize("M", .{})[0];
        const line_height = zgui.getTextLineHeight() + 2;
        return .{ .advance = advance, .line_height = line_height, .gutter = 22 + @as(f32, @floatFromInt(digits)) * advance + 10 };
    }

    /// Draws `text` (no line breaks) at visual column `column`, tabs expanded; returns the column after it.
    fn drawSpan(list: zgui.DrawList, origin: [2]f32, geom: Geometry, column: usize, text: []const u8, paint: u32, clip_right: f32) usize {
        var at = column;
        var start: usize = 0;
        var index: usize = 0;
        while (index <= text.len) : (index += 1) {
            const at_tab = index < text.len and text[index] == '\t';
            if (index < text.len and !at_tab) continue;
            if (index > start) {
                const piece = text[start..index];
                const x = origin[0] + @as(f32, @floatFromInt(at)) * geom.advance;
                if (x < clip_right) list.addTextUnformatted(.{ x, origin[1] }, paint, piece);
                at = model.visualEnd(at, piece);
            }
            if (at_tab) at = model.advanceColumn(at, '\t');
            start = index + 1;
        }
        return at;
    }

    fn drawTokens(list: zgui.DrawList, origin: [2]f32, geom: Geometry, line: []const u8, tokens: []const lexer.Token, palette_colors: *const Colors, dimmed: bool, clip_right: f32) usize {
        var column: usize = 0;
        var cursor: usize = 0;
        const fade: f32 = if (dimmed) 0.55 else 1.0;
        for (tokens) |token| {
            const start = @min(token.column, line.len);
            const end = @min(start + token.length, line.len);
            if (start > cursor) column = drawSpan(list, origin, geom, column, line[cursor..start], fadeColor(palette_colors.text, fade), clip_right);
            column = drawSpan(list, origin, geom, column, line[start..end], fadeColor(palette_colors.tokens[@intFromEnum(token.kind)], fade), clip_right);
            cursor = end;
        }
        if (cursor < line.len) column = drawSpan(list, origin, geom, column, line[cursor..], fadeColor(palette_colors.text, fade), clip_right);
        return column;
    }

    fn fadeColor(packed_color: u32, factor: f32) u32 {
        if (factor >= 1.0) return packed_color;
        const alpha: u32 = @intFromFloat(@as(f32, @floatFromInt(packed_color >> 24)) * factor);
        return (packed_color & 0x00FFFFFF) | (alpha << 24);
    }

    fn drawBreakpointMark(list: zgui.DrawList, center: [2]f32, breakpoint: *const Breakpoint, palette_colors: *const Colors) void {
        const radius: f32 = 5;
        if (!breakpoint.enabled) {
            list.addCircle(.{ .p = center, .r = radius, .col = palette_colors.breakpoint, .thickness = 1.5 });
        } else if (breakpoint.logText().len > 0) {
            list.addTriangleFilled(.{ .p1 = .{ center[0], center[1] - radius - 1 }, .p2 = .{ center[0] + radius + 1, center[1] }, .p3 = .{ center[0], center[1] + radius + 1 }, .col = palette_colors.log_point });
            list.addTriangleFilled(.{ .p1 = .{ center[0], center[1] - radius - 1 }, .p2 = .{ center[0] - radius - 1, center[1] }, .p3 = .{ center[0], center[1] + radius + 1 }, .col = palette_colors.log_point });
        } else if (!breakpoint.verified) {
            list.addCircle(.{ .p = center, .r = radius, .col = palette_colors.dim, .thickness = 1.5 });
        } else {
            list.addCircleFilled(.{ .p = center, .r = radius, .col = if (breakpoint.conditionText().len > 0) palette_colors.conditional else palette_colors.breakpoint });
        }
    }

    fn drawArrow(list: zgui.DrawList, center: [2]f32, paint: u32, hollow: bool) void {
        const p1 = [2]f32{ center[0] - 5, center[1] - 5 };
        const p2 = [2]f32{ center[0] + 5, center[1] };
        const p3 = [2]f32{ center[0] - 5, center[1] + 5 };
        if (hollow) {
            list.addLine(.{ .p1 = p1, .p2 = p2, .col = paint, .thickness = 1.5 });
            list.addLine(.{ .p1 = p2, .p2 = p3, .col = paint, .thickness = 1.5 });
            list.addLine(.{ .p1 = p3, .p2 = p1, .col = paint, .thickness = 1.5 });
        } else list.addTriangleFilled(.{ .p1 = p1, .p2 = p2, .p3 = p3, .col = paint });
    }

    /// Scrolls the child window so row `row` shows, when asked to.
    fn applyScroll(self: *Panel, line_height: f32, rows: usize) void {
        const row = self.scroll_row orelse return;
        self.scroll_row = null;
        const height = zgui.getContentRegionAvail()[1];
        const top = zgui.getScrollY();
        const y = @as(f32, @floatFromInt(@min(row, rows))) * line_height;
        const margin = line_height * 3;
        if (self.scroll_force or y < top + margin or y + line_height > top + height - margin) {
            zgui.setScrollY(@max(0, y - height * 0.4));
        }
    }

    fn drawSource(self: *Panel, session: *Session, watches: *watch_panel.Watches) void {
        _ = watches;
        const file = self.current orelse {
            say(palette.text_disabled, "No source shown. Run to a stop, or enter a function name above.", .{});
            return;
        };
        if (file.loading) return say(palette.text_disabled, "Loading {s}...", .{file.path});
        const lexed = file.lexed orelse {
            say(palette.fault, "Cannot read {s}", .{file.path});
            return;
        };
        zgui.pushFont(theme.mono(), theme.mono_size);
        defer zgui.popFont();
        const palette_colors = colors();
        var digits: usize = 3;
        var count = lexed.lineCount();
        while (count >= 1000) : (count /= 10) digits += 1;
        const geom = geometry(digits);
        zgui.pushStyleVar2f(.{ .idx = .item_spacing, .v = .{ 0, 0 } });
        defer zgui.popStyleVar(.{});
        const content_width = geom.gutter + @as(f32, @floatFromInt(file.max_columns + 8)) * geom.advance;
        if (!zgui.beginChild("##source_lines", .{ .window_flags = .{ .horizontal_scrollbar = true } })) {
            zgui.endChild();
            return;
        }
        defer zgui.endChild();
        self.applyScroll(geom.line_height, lexed.lineCount());
        const list = zgui.getWindowDrawList();
        const mouse = zgui.getMousePos();
        const window_hovered = zgui.isWindowHovered(.{});
        const clicked = zgui.isMouseClicked(.left);
        const right_clicked = zgui.isMouseClicked(.right);
        const window_pos = zgui.getWindowPos();
        const window_width = zgui.getWindowWidth();
        const clip_right = window_pos[0] + window_width + 4;

        var hovered_word: ?[]const u8 = null;
        var clipper = zgui.ListClipper.init();
        clipper.begin(@intCast(lexed.lineCount()), geom.line_height);
        while (clipper.step()) {
            var row: usize = @intCast(clipper.DisplayStart);
            while (row < @as(usize, @intCast(clipper.DisplayEnd))) : (row += 1) {
                const pos = zgui.getCursorScreenPos();
                zgui.dummy(.{ .w = content_width, .h = geom.line_height });
                const line_number: u32 = @intCast(row + 1);
                const line_text = lexed.lineText(file.text, row);
                const text_x = pos[0] + geom.gutter;
                const hovered_row = window_hovered and mouse[1] >= pos[1] and mouse[1] < pos[1] + geom.line_height;

                if (self.find_line != null and self.find_line.? == row) list.addRectFilled(.{ .pmin = pos, .pmax = .{ pos[0] + content_width, pos[1] + geom.line_height }, .col = palette_colors.found_line });
                var is_stop_line = false;
                var is_caller = false;
                if (self.at_stop) {
                    for (self.state.frames.items, 0..) |frame, index| {
                        if (frame.line != line_number or !std.mem.eql(u8, frame.path, file.path)) continue;
                        if (index == self.state.selected) is_stop_line = true else is_caller = true;
                    }
                }
                if (is_stop_line) list.addRectFilled(.{ .pmin = pos, .pmax = .{ pos[0] + content_width, pos[1] + geom.line_height }, .col = palette_colors.current_line });

                // Gutter.
                const center_y = pos[1] + geom.line_height / 2;
                var number_buffer: [16]u8 = undefined;
                const number_text = std.fmt.bufPrint(&number_buffer, "{d}", .{line_number}) catch "";
                const number_x = pos[0] + 22 + @as(f32, @floatFromInt(digits - number_text.len)) * geom.advance;
                list.addTextUnformatted(.{ number_x, pos[1] + 1 }, if (hovered_row) palette_colors.text else palette_colors.gutter, number_text);
                if (file.breakpointAt(line_number)) |breakpoint| {
                    drawBreakpointMark(list, .{ pos[0] + 10, center_y }, breakpoint, &palette_colors);
                } else if (file.temporary_line == line_number) {
                    list.addCircle(.{ .p = .{ pos[0] + 10, center_y }, .r = 5, .col = palette_colors.accent, .thickness = 1.5 });
                } else if (hovered_row and mouse[0] < text_x) {
                    list.addCircleFilled(.{ .p = .{ pos[0] + 10, center_y }, .r = 4, .col = fadeColor(palette_colors.breakpoint, 0.35) });
                }
                if (is_stop_line) {
                    const reason_color = if (self.stop_reason == .data_breakpoint and self.state.selected == 0) palette_colors.fault else palette_colors.accent;
                    drawArrow(list, .{ pos[0] + 10, center_y }, reason_color, false);
                } else if (is_caller) drawArrow(list, .{ pos[0] + 10, center_y }, palette_colors.dim, true);

                // Text.
                const dimmed = file.code_known and !model.hasCode(file.code_lines, line_number);
                const end_column = drawTokens(list, .{ text_x, pos[1] + 1 }, geom, line_text, lexed.tokensOf(row), &palette_colors, dimmed, clip_right);

                // Inline values and the watchpoint note, after the stop line.
                if (is_stop_line) {
                    var column = end_column + 3;
                    if (self.stop_reason == .data_breakpoint and self.state.selected == 0) {
                        column = drawSpan(list, .{ text_x, pos[1] + 1 }, geom, column, "watchpoint hit", palette_colors.fault, clip_right) + 2;
                    }
                    for (self.inline_values.items) |value| {
                        var buffer: [96]u8 = undefined;
                        const text = std.fmt.bufPrint(&buffer, "{s} = {s}  ", .{ value.name[0..value.name_len], value.value[0..value.value_len] }) catch continue;
                        column = drawSpan(list, .{ text_x, pos[1] + 1 }, geom, column, text, palette_colors.info, clip_right);
                    }
                }

                // Pointer.
                if (hovered_row) {
                    if (mouse[0] < text_x) {
                        if (clicked) self.toggleBreakpointAndSync(session, file, line_number);
                        if (right_clicked) {
                            self.menu = .{ .line = line_number };
                            zgui.openPopup("##line_menu", .{});
                        }
                    } else {
                        const offset = byteAtColumn(line_text, @intFromFloat(@max(0, (mouse[0] - text_x) / geom.advance)));
                        const word = model.wordAt(line_text, offset);
                        if (word) |known| hovered_word = known;
                        if (right_clicked) {
                            self.menu = .{ .line = line_number };
                            @memset(&self.menu.word, 0);
                            if (word) |known| if (known.len < self.menu.word.len) @memcpy(self.menu.word[0..known.len], known);
                            zgui.openPopup("##text_menu", .{});
                        }
                        if (clicked and zgui.isKeyDown(.left_ctrl)) if (word) |known| self.locate(session, known);
                    }
                }
            }
        }
        clipper.end();
        if (hovered_word) |word| {
            self.requestHover(session, word);
            if (self.hover.answered and std.mem.eql(u8, std.mem.sliceTo(&self.hover.word, 0), word)) {
                if (zgui.beginTooltip()) {
                    say(null, "{s} = {s}", .{ word, self.hover.result[0..self.hover.result_len] });
                    if (self.hover.kind_len > 0) say(palette.text_dim, "{s}", .{self.hover.kind[0..self.hover.kind_len]});
                    zgui.endTooltip();
                }
            }
        }
    }

    fn byteAtColumn(line: []const u8, column: usize) usize {
        var at: usize = 0;
        for (line, 0..) |byte, index| {
            const next = model.advanceColumn(at, byte);
            if (column < next) return index;
            at = next;
        }
        return line.len;
    }

    fn toggleBreakpointAndSync(self: *Panel, session: *Session, file: *File, line: u32) void {
        // A line without code gets the breakpoint of the next line with code from the debugger; the mark
        // shows as unverified until it answers.
        self.toggleBreakpoint(file, line);
        self.syncBreakpoints(session);
    }

    fn drawListing(self: *Panel, session: *Session, watches: *watch_panel.Watches) void {
        _ = watches;
        if (self.rows.len == 0) {
            say(palette.text_disabled, "Disassembly shows at a stop, or after entering an address or symbol above.", .{});
            return;
        }
        zgui.pushFont(theme.mono(), theme.mono_size);
        defer zgui.popFont();
        const palette_colors = colors();
        const geom = geometry(6);
        zgui.pushStyleVar2f(.{ .idx = .item_spacing, .v = .{ 0, 0 } });
        defer zgui.popStyleVar(.{});
        if (!zgui.beginChild("##listing_rows", .{ .window_flags = .{ .horizontal_scrollbar = true } })) {
            zgui.endChild();
            return;
        }
        defer zgui.endChild();
        self.applyScroll(geom.line_height, self.rows.len);
        const list = zgui.getWindowDrawList();
        const mouse = zgui.getMousePos();
        const window_hovered = zgui.isWindowHovered(.{});
        const clicked = zgui.isMouseClicked(.left);
        const right_clicked = zgui.isMouseClicked(.right);
        const window_pos = zgui.getWindowPos();
        const clip_right = window_pos[0] + zgui.getWindowWidth() + 4;
        const frame_address: ?u32 = if (self.at_stop and self.state.selected < self.state.frames.items.len) self.state.frames.items[self.state.selected].address else null;
        const content_width = geom.gutter + 70 * geom.advance;

        var clipper = zgui.ListClipper.init();
        clipper.begin(@intCast(self.rows.len + 2), geom.line_height);
        while (clipper.step()) {
            var index: usize = @intCast(clipper.DisplayStart);
            while (index < @as(usize, @intCast(clipper.DisplayEnd))) : (index += 1) {
                const pos = zgui.getCursorScreenPos();
                zgui.dummy(.{ .w = content_width, .h = geom.line_height });
                const text_x = pos[0] + geom.gutter - 6 * geom.advance;
                // First and last rows load more.
                if (index == 0 or index == self.rows.len + 1) {
                    list.addTextUnformatted(.{ text_x, pos[1] + 1 }, palette_colors.info, if (index == 0) "-- more before --" else "-- more after --");
                    if (window_hovered and clicked and mouse[1] >= pos[1] and mouse[1] < pos[1] + geom.line_height) {
                        if (index == 0) self.listing_before *= 2 else self.listing_after *= 2;
                        self.listing_dirty = true;
                    }
                    continue;
                }
                const row = self.rows[index - 1];
                const hovered_row = window_hovered and mouse[1] >= pos[1] and mouse[1] < pos[1] + geom.line_height;
                const center_y = pos[1] + geom.line_height / 2;
                if (row.is_source) {
                    var buffer: [512]u8 = undefined;
                    const text = std.fmt.bufPrint(&buffer, "{s}:{d}  {s}", .{ std.fs.path.basename(row.path), row.line, row.text }) catch "";
                    list.addTextUnformatted(.{ text_x, pos[1] + 1 }, palette_colors.dim, text);
                    if (hovered_row and mouse[0] < text_x and clicked) if (self.fileFor(session, row.path)) |file| self.toggleBreakpointAndSync(session, file, row.line);
                    if (fileHasBreakpoint(self, row.path, row.line)) |breakpoint| drawBreakpointMark(list, .{ pos[0] + 10, center_y }, breakpoint, &palette_colors);
                    continue;
                }
                const is_stop = frame_address != null and frame_address.? == row.address;
                if (is_stop) list.addRectFilled(.{ .pmin = pos, .pmax = .{ pos[0] + content_width, pos[1] + geom.line_height }, .col = palette_colors.current_line });
                for (self.instruction_breakpoints.items) |address| if (address == row.address) {
                    list.addCircleFilled(.{ .p = .{ pos[0] + 10, center_y }, .r = 5, .col = palette_colors.breakpoint });
                };
                if (self.temporary_address != null and self.temporary_address.? == row.address) list.addCircle(.{ .p = .{ pos[0] + 10, center_y }, .r = 5, .col = palette_colors.accent, .thickness = 1.5 });
                if (is_stop) drawArrow(list, .{ pos[0] + 10, center_y }, palette_colors.accent, false);
                var address_buffer: [16]u8 = undefined;
                const address_text = std.fmt.bufPrint(&address_buffer, "{x:0>6}", .{row.address}) catch "";
                list.addTextUnformatted(.{ pos[0] + 22, pos[1] + 1 }, palette_colors.gutter, address_text);
                if (row.symbol.len > 0) {
                    var symbol_buffer: [96]u8 = undefined;
                    const symbol_text = std.fmt.bufPrint(&symbol_buffer, "<{s}>", .{row.symbol}) catch "";
                    list.addTextUnformatted(.{ text_x + 34 * geom.advance, pos[1] + 1 }, palette_colors.accent, symbol_text);
                }
                list.addTextUnformatted(.{ text_x + 8 * geom.advance, pos[1] + 1 }, palette_colors.gutter, row.bytes);
                if (self.listing_lexed) |lexed| {
                    const line_text = lexed.lineText(self.listing_text, row.lexed_line);
                    const trimmed = std.mem.trimStart(u8, line_text, "\t");
                    const tokens = lexed.tokensOf(row.lexed_line);
                    // The text starts after the leading tab the lexer needs: shift the token columns by hand.
                    var column: usize = 0;
                    var cursor: usize = 0;
                    const base = [2]f32{ text_x + 20 * geom.advance, pos[1] + 1 };
                    for (tokens) |token| {
                        const start = @min(token.column -| 1, trimmed.len);
                        const end = @min(start + token.length, trimmed.len);
                        if (start > cursor) column = drawSpan(list, base, geom, column, trimmed[cursor..start], palette_colors.text, clip_right);
                        column = drawSpan(list, base, geom, column, trimmed[start..end], palette_colors.tokens[@intFromEnum(token.kind)], clip_right);
                        cursor = end;
                    }
                    if (cursor < trimmed.len) _ = drawSpan(list, base, geom, column, trimmed[cursor..], palette_colors.text, clip_right);
                }
                if (hovered_row and window_hovered) {
                    if (clicked and mouse[0] < text_x) self.toggleInstructionBreakpointAndSync(session, row.address);
                    if (right_clicked) {
                        self.menu = .{ .address = row.address };
                        zgui.openPopup("##instruction_menu", .{});
                    }
                }
            }
        }
        clipper.end();
    }

    fn fileHasBreakpoint(self: *Panel, path: []const u8, line: u32) ?*const Breakpoint {
        for (self.files.items) |file| {
            if (std.mem.eql(u8, file.path, path)) return file.breakpointAt(line);
        }
        return null;
    }

    fn toggleInstructionBreakpointAndSync(self: *Panel, session: *Session, address: u32) void {
        self.toggleInstructionBreakpoint(address);
        self.syncBreakpoints(session);
    }

    /// Control-flow history panel.
    pub fn drawFlow(self: *Panel, session: *Session) void {
        self.flow_wanted = true;
        if (zgui.button("Refresh", .{})) self.flow_stop = std.math.maxInt(u32);
        if (flow_panel.draw(self.flow.items)) |click| self.locateAddress(session, click.address);
    }

    /// Post-mortem panel (shares the history entries of the History panel).
    pub fn drawPostmortem(self: *Panel, session: *Session, snapshot: *const session_mod.Snapshot) void {
        self.flow_wanted = true;
        if (postmortem_panel.draw(snapshot, self.state, self.flow.items)) |address| self.locateAddress(session, address);
    }

    /// Breakpoints panel: line, function and instruction breakpoints and the exceptions to stop on.
    pub fn drawBreakpoints(self: *Panel, session: *Session) void {
        zgui.textUnformatted("Exceptions");
        for (exception_filters, &self.exceptions) |entry, *on| {
            if (zgui.checkbox(entry.label, .{ .v = on })) self.exceptions_dirty = true;
            zgui.sameLine(.{});
        }
        zgui.newLine();
        zgui.separator();
        zgui.setNextItemWidth(180);
        const submitted = zgui.inputTextWithHint("##function", .{ .hint = "function name", .buf = self.function_input[0..], .flags = .{ .enter_returns_true = true } });
        zgui.sameLine(.{});
        if (zgui.button("Add function breakpoint", .{}) or submitted) {
            if (self.function_input[0] != 0) {
                self.function_breakpoints.append(self.gpa, .{ .name = self.function_input }) catch {};
                self.function_breakpoints_dirty = true;
                @memset(&self.function_input, 0);
            }
        }
        zgui.separator();
        if (!zgui.beginChild("##breakpoint_list", .{})) {
            zgui.endChild();
            return;
        }
        defer zgui.endChild();
        var removed_function: ?usize = null;
        for (self.function_breakpoints.items, 0..) |*function, index| {
            zgui.pushIntId(@intCast(index));
            defer zgui.popId();
            var changed = false;
            if (zgui.checkbox("##on", .{ .v = &function.enabled })) changed = true;
            zgui.sameLine(.{});
            say(palette.accent, "{s}()", .{std.mem.sliceTo(&function.name, 0)});
            changed = drawOptions(&function.condition, &function.hit_condition, &function.log_message) or changed;
            if (zgui.smallButton("Remove")) removed_function = index;
            if (changed) self.function_breakpoints_dirty = true;
        }
        if (removed_function) |index| {
            _ = self.function_breakpoints.orderedRemove(index);
            self.function_breakpoints_dirty = true;
        }
        for (self.files.items) |file| {
            var removed: ?u32 = null;
            for (file.breakpoints.items) |*breakpoint| {
                zgui.pushIntId(@intCast(breakpoint.line));
                defer zgui.popId();
                var changed = false;
                if (zgui.checkbox("##on", .{ .v = &breakpoint.enabled })) changed = true;
                zgui.sameLine(.{});
                var label: [160:0]u8 = undefined;
                const slash = std.mem.lastIndexOfScalar(u8, file.path, '/');
                const text = std.fmt.bufPrintSentinel(&label, "{s}:{d}", .{ file.path[if (slash) |at| at + 1 else 0..], breakpoint.line }, 0) catch continue;
                if (zgui.selectable(text, .{ .w = 200 })) self.navigate(session, file.path, breakpoint.line, true);
                if (!breakpoint.verified) {
                    zgui.sameLine(.{});
                    say(palette.fault, "no code", .{});
                }
                changed = drawOptions(&breakpoint.condition, &breakpoint.hit_condition, &breakpoint.log_message) or changed;
                if (zgui.smallButton("Remove")) removed = breakpoint.line;
                if (changed) file.breakpoints_dirty = true;
            }
            if (removed) |line| self.toggleBreakpoint(file, line);
        }
        var removed_instruction: ?usize = null;
        for (self.instruction_breakpoints.items, 0..) |address, index| {
            zgui.pushIntId(@intCast(index));
            defer zgui.popId();
            say(null, "0x{x:0>6}", .{address});
            zgui.sameLine(.{});
            if (zgui.smallButton("Remove")) removed_instruction = index;
        }
        if (removed_instruction) |index| self.toggleInstructionBreakpoint(self.instruction_breakpoints.items[index]);
    }

    /// Condition, hit condition and log message inputs of one breakpoint; true when one changed.
    fn drawOptions(condition: *[text_len:0]u8, hit_condition: *[text_len:0]u8, log_message: *[text_len:0]u8) bool {
        var changed = false;
        zgui.setNextItemWidth(260);
        if (zgui.inputTextWithHint("##condition", .{ .hint = "condition (C expression)", .buf = condition[0..] })) changed = true;
        zgui.setNextItemWidth(260);
        if (zgui.inputTextWithHint("##hits", .{ .hint = "hit condition (N, >= N, % N)", .buf = hit_condition[0..] })) changed = true;
        zgui.setNextItemWidth(260);
        if (zgui.inputTextWithHint("##log", .{ .hint = "log message (makes a log point)", .buf = log_message[0..] })) changed = true;
        return changed;
    }

    fn drawMenus(self: *Panel, session: *Session, watches: *watch_panel.Watches) void {
        if (zgui.beginPopup("##line_menu", .{})) {
            defer zgui.endPopup();
            const file = self.current orelse return;
            const line = self.menu.line;
            say(palette.text_disabled, "Line {d}", .{line});
            if (file.breakpointAt(line)) |breakpoint| {
                var changed = false;
                if (zgui.checkbox("Enabled", .{ .v = &breakpoint.enabled })) changed = true;
                zgui.setNextItemWidth(260);
                if (zgui.inputTextWithHint("##condition", .{ .hint = "condition (C expression)", .buf = breakpoint.condition[0..] })) changed = true;
                zgui.setNextItemWidth(260);
                if (zgui.inputTextWithHint("##log", .{ .hint = "log message (makes a log point)", .buf = breakpoint.log_message[0..] })) changed = true;
                zgui.setNextItemWidth(260);
                if (zgui.inputTextWithHint("##hits", .{ .hint = "hit condition (N, >= N, % N)", .buf = breakpoint.hit_condition[0..] })) changed = true;
                if (changed) file.breakpoints_dirty = true;
                if (zgui.menuItem("Remove breakpoint", .{})) self.toggleBreakpointAndSync(session, file, line);
            } else if (zgui.menuItem("Add breakpoint", .{})) self.toggleBreakpointAndSync(session, file, line);
            zgui.separator();
            if (zgui.menuItem("Run to this line", .{ .enabled = self.at_stop })) self.runToLine(session, file, line);
            if (zgui.menuItem("Open in editor", .{ .enabled = self.editor.len > 0 })) self.openInEditor(file.path, line);
            if (zgui.menuItem("Copy line", .{})) {
                if (file.lexed) |lexed| {
                    var buffer: [512:0]u8 = undefined;
                    const text = lexed.lineText(file.text, line - 1);
                    const size = @min(text.len, buffer.len);
                    @memcpy(buffer[0..size], text[0..size]);
                    buffer[size] = 0;
                    zgui.setClipboardText(buffer[0..size :0]);
                }
            }
        }
        if (zgui.beginPopup("##text_menu", .{})) {
            defer zgui.endPopup();
            const file = self.current orelse return;
            const word = std.mem.sliceTo(&self.menu.word, 0);
            if (word.len > 0) {
                say(palette.text_disabled, "{s}", .{word});
                var buffer: [96]u8 = undefined;
                if (zgui.menuItem("Add watch", .{})) _ = watches.user().add(word);
                if (zgui.menuItem("Plot", .{})) {
                    const text = std.fmt.bufPrint(&buffer, "{s} [plot]", .{word}) catch word;
                    _ = watches.user().add(text);
                }
                if (zgui.menuItem("Go to definition (functions)", .{})) self.locate(session, word);
                zgui.separator();
            }
            if (zgui.menuItem("Run to this line", .{ .enabled = self.at_stop })) self.runToLine(session, file, self.menu.line);
            if (zgui.menuItem("Toggle breakpoint", .{})) self.toggleBreakpointAndSync(session, file, self.menu.line);
            if (zgui.menuItem("Open in editor", .{ .enabled = self.editor.len > 0 })) self.openInEditor(file.path, self.menu.line);
        }
        if (zgui.beginPopup("##instruction_menu", .{})) {
            defer zgui.endPopup();
            say(palette.text_disabled, "0x{x:0>6}", .{self.menu.address});
            if (zgui.menuItem("Toggle breakpoint", .{})) self.toggleInstructionBreakpointAndSync(session, self.menu.address);
            if (zgui.menuItem("Run to this instruction", .{ .enabled = self.at_stop })) self.runToAddress(session, self.menu.address);
        }
    }
};
