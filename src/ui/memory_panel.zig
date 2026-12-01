//! Memory grid: 16-bit words at 22-bit word addresses, read through DAP
//! (`readMemory`), with go to address or symbol, paging, in-place edit
//! (`writeMemory`), words changed since the previous read highlighted, and data
//! breakpoints on a selected range (`dataBreakpointInfo`, `setDataBreakpoints`).
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const json = std.json;
const zgui = @import("zgui");
const session_mod = @import("session.zig");
const theme = @import("theme.zig");
const model = @import("memory_model.zig");

const Session = session_mod.Session;
const palette = theme.palette;

const words_per_row = model.words_per_row;
const max_rows = model.max_rows;
const text_len = 64;
const changed_color = [4]f32{ 1, 0.65, 0.2, 1 };

const RequestKind = enum { read, write, info, data_breakpoints };

const Request = struct {
    kind: RequestKind,
    /// `read`: generation of the window asked for, older answers are dropped.
    window: u32 = 0,
    /// `info`: access type the breakpoint was asked with.
    access: Access = .write,
};

const Access = enum {
    write,
    read,
    read_write,

    fn label(self: Access) [:0]const u8 {
        return switch (self) {
            .write => "write",
            .read => "read",
            .read_write => "read/write",
        };
    }

    fn dap(self: Access) []const u8 {
        return switch (self) {
            .write => "write",
            .read => "read",
            .read_write => "readWrite",
        };
    }
};

const DataBreakpoint = struct {
    data_id: []u8,
    description: []u8,
    access: Access,
};

pub const Panel = struct {
    gpa: std.mem.Allocator,
    requests: std.AutoHashMapUnmanaged(u32, Request) = .empty,
    next_tag: u32 = 1,
    answers: std.ArrayList(session_mod.Answer) = .empty,

    /// First word address of the window, and the rows it holds.
    base: u32 = 0,
    rows: u32 = 16,
    words: [max_rows * words_per_row]u16 = undefined,
    previous: [max_rows * words_per_row]u16 = undefined,
    /// Words of `words` the emulator returned; the rest is unmapped.
    known: usize = 0,
    has_previous: bool = false,
    /// Counts the windows asked for, so that an answer for an old one is dropped.
    window: u32 = 0,
    /// Window to ask for: set by navigation, a stop or an edit.
    refresh_wanted: bool = true,
    refresh_stop: u32 = std.math.maxInt(u32),
    reference_text: [text_len:0]u8 = std.mem.zeroes([text_len:0]u8),
    goto_input: [text_len:0]u8 = std.mem.zeroes([text_len:0]u8),
    message: [96]u8 = undefined,
    message_len: u8 = 0,

    /// Selected range of word indices into the window.
    selection_first: ?u32 = null,
    selection_last: u32 = 0,
    editing: ?u32 = null,
    edit_buffer: [8:0]u8 = std.mem.zeroes([8:0]u8),
    edit_focus: bool = false,
    access: Access = .write,

    data_breakpoints: std.ArrayList(DataBreakpoint) = .empty,
    data_breakpoints_dirty: bool = false,
    run_seen: u64 = std.math.maxInt(u64),
    /// The grid is shown: reads are only made while it is.
    wanted: bool = false,

    pub fn init(gpa: std.mem.Allocator) Panel {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Panel) void {
        self.requests.deinit(self.gpa);
        self.answers.deinit(self.gpa);
        self.clearDataBreakpoints();
        self.data_breakpoints.deinit(self.gpa);
    }

    fn clearDataBreakpoints(self: *Panel) void {
        for (self.data_breakpoints.items) |point| {
            self.gpa.free(point.data_id);
            self.gpa.free(point.description);
        }
        self.data_breakpoints.clearRetainingCapacity();
    }

    fn setMessage(self: *Panel, text: []const u8) void {
        const size = @min(text.len, self.message.len);
        @memcpy(self.message[0..size], text[0..size]);
        self.message_len = @intCast(size);
    }

    fn track(self: *Panel, request: Request) u32 {
        const tag = session_mod.debug_tag | (self.next_tag & ~(session_mod.debug_tag | session_mod.source_tag));
        self.next_tag +%= 1;
        self.requests.put(self.gpa, tag, request) catch {};
        return tag;
    }

    /// Shows the window starting at `text`: a hex address or a symbol, resolved by the emulator.
    pub fn goTo(self: *Panel, text: []const u8) void {
        const size = @min(text.len, self.reference_text.len);
        @memcpy(self.reference_text[0..size], text[0..size]);
        self.reference_text[size] = 0;
        self.refresh_wanted = true;
        self.selection_first = null;
        self.editing = null;
        self.has_previous = false;
    }

    fn page(self: *Panel, delta: i64) void {
        const next = @as(i64, self.base) + delta;
        const clamped: u32 = @intCast(std.math.clamp(next, 0, 0x3F_FFFF));
        var buffer: [16]u8 = undefined;
        self.goTo(model.formatReference(&buffer, clamped));
    }

    fn requestRead(self: *Panel, session: *Session) void {
        self.refresh_wanted = false;
        self.window +%= 1;
        const reference = std.mem.sliceTo(&self.reference_text, 0);
        const tag = self.track(.{ .kind = .read, .window = self.window });
        session.call("readMemory", .{ .memoryReference = if (reference.len > 0) reference else "0x000000", .count = self.rows * words_per_row * 2 }, tag);
    }

    fn applyRead(self: *Panel, body: []const u8) void {
        const parsed = json.parseFromSlice(json.Value, self.gpa, body, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const object = parsed.value.object;
        const address = if (object.get("address")) |value| (if (value == .string) model.parseReference(value.string) else null) else null;
        if (address) |first| {
            self.base = first;
            // Keeps the reference as the resolved address: paging and refreshes read the same place.
            var buffer: [16]u8 = undefined;
            const text = model.formatReference(&buffer, first);
            @memcpy(self.reference_text[0..text.len], text);
            self.reference_text[text.len] = 0;
        }
        if (self.known > 0) {
            @memcpy(self.previous[0..self.known], self.words[0..self.known]);
            self.has_previous = true;
        }
        const data = if (object.get("data")) |value| (if (value == .string) value.string else "") else "";
        self.known = model.decodeWords(data, &self.words);
    }

    fn applyInfo(self: *Panel, request_info: Request, body: []const u8) void {
        const parsed = json.parseFromSlice(json.Value, self.gpa, body, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const object = parsed.value.object;
        const id = if (object.get("dataId")) |value| (if (value == .string) value.string else null) else null;
        const description = if (object.get("description")) |value| (if (value == .string) value.string else "") else "";
        const data_id = id orelse return self.setMessage(description);
        for (self.data_breakpoints.items) |point| if (std.mem.eql(u8, point.data_id, data_id) and point.access == request_info.access) return;
        const point: DataBreakpoint = .{
            .data_id = self.gpa.dupe(u8, data_id) catch return,
            .description = self.gpa.dupe(u8, description) catch return,
            .access = request_info.access,
        };
        self.data_breakpoints.append(self.gpa, point) catch return;
        self.data_breakpoints_dirty = true;
    }

    fn sendDataBreakpoints(self: *Panel, session: *Session) void {
        self.data_breakpoints_dirty = false;
        const Item = struct { dataId: []const u8, accessType: []const u8 };
        var items: std.ArrayList(Item) = .empty;
        defer items.deinit(self.gpa);
        for (self.data_breakpoints.items) |point| items.append(self.gpa, .{ .dataId = point.data_id, .accessType = point.access.dap() }) catch return;
        const tag = self.track(.{ .kind = .data_breakpoints });
        session.call("setDataBreakpoints", .{ .breakpoints = items.items }, tag);
    }

    /// Once per frame, whether or not the panel is shown: answers, reads, breakpoints to send.
    pub fn pump(self: *Panel, session: *Session, snapshot: *const session_mod.Snapshot) void {
        self.answers.clearRetainingCapacity();
        session.takeAnswers(&self.answers, .debug);
        defer for (self.answers.items) |reply| session.freeAnswer(reply);
        var run: u64 = 0;
        {
            session.data.lock();
            defer session.data.unlock();
            run = session.data.run_generation;
        }
        if (run != self.run_seen) {
            // A new run knows none of the data breakpoints, and its memory is another one.
            self.run_seen = run;
            self.requests.clearRetainingCapacity();
            self.data_breakpoints_dirty = self.data_breakpoints.items.len > 0;
            self.refresh_stop = std.math.maxInt(u32);
            self.has_previous = false;
            self.known = 0;
        }
        for (self.answers.items) |reply| {
            const found = (self.requests.fetchRemove(reply.tag) orelse continue).value;
            switch (found.kind) {
                .read => {
                    if (found.window != self.window) continue;
                    if (reply.ok) self.applyRead(reply.text) else {
                        self.known = 0;
                        self.setMessage(reply.text);
                    }
                },
                .write => {
                    if (!reply.ok) self.setMessage(reply.text);
                    self.refresh_wanted = true;
                },
                .info => if (reply.ok) self.applyInfo(found, reply.text) else self.setMessage(reply.text),
                .data_breakpoints => if (!reply.ok) self.setMessage(reply.text),
            }
        }
        if (snapshot.state != .held) return;
        if (self.data_breakpoints_dirty) self.sendDataBreakpoints(session);
        if (self.wanted and (self.refresh_wanted or self.refresh_stop != snapshot.stops)) {
            self.refresh_stop = snapshot.stops;
            self.requestRead(session);
        }
    }

    fn write(self: *Panel, session: *Session, index: u32, value: u16) void {
        var address_buffer: [16]u8 = undefined;
        var data: [4]u8 = undefined;
        const tag = self.track(.{ .kind = .write });
        session.call("writeMemory", .{
            .memoryReference = model.formatReference(&address_buffer, self.base + index),
            .data = model.encodeWord(value, &data),
        }, tag);
    }

    fn askDataBreakpoint(self: *Panel, session: *Session) void {
        const first = self.selection_first orelse return;
        const low = @min(first, self.selection_last);
        const high = @max(first, self.selection_last);
        var address_buffer: [16]u8 = undefined;
        const tag = self.track(.{ .kind = .info, .access = self.access });
        session.call("dataBreakpointInfo", .{
            .name = model.formatReference(&address_buffer, self.base + low),
            .bytes = (high - low + 1) * 2,
        }, tag);
    }

    pub fn draw(self: *Panel, session: *Session, snapshot: *const session_mod.Snapshot) void {
        self.wanted = true;
        const held = snapshot.state == .held;
        zgui.setNextItemWidth(160);
        if (zgui.inputTextWithHint("##goto", .{ .hint = "address or symbol", .buf = self.goto_input[0..], .flags = .{ .enter_returns_true = true } })) {
            const text = std.mem.trim(u8, std.mem.sliceTo(&self.goto_input, 0), " ");
            if (text.len > 0) self.goTo(text);
        }
        zgui.sameLine(.{});
        if (zgui.button("<", .{})) self.page(-@as(i64, self.rows * words_per_row));
        zgui.sameLine(.{});
        if (zgui.button(">", .{})) self.page(self.rows * words_per_row);
        zgui.sameLine(.{});
        if (zgui.button("Refresh", .{})) self.refresh_wanted = true;
        if (!held) {
            zgui.sameLine(.{});
            zgui.textUnformatted(if (snapshot.state == .running) "running: values of the last stop" else "no stopped program");
        }
        if (self.message_len > 0) {
            zgui.sameLine(.{});
            zgui.textUnformatted(self.message[0..self.message_len]);
        }

        const footer = zgui.getTextLineHeightWithSpacing() * (2 + @as(f32, @floatFromInt(self.data_breakpoints.items.len)));
        const avail = zgui.getContentRegionAvail();
        const line = zgui.getTextLineHeightWithSpacing();
        const wanted_rows: u32 = @intFromFloat(std.math.clamp((avail[1] - footer) / line - 1, 4, max_rows));
        if (wanted_rows != self.rows) {
            self.rows = wanted_rows;
            self.refresh_wanted = true;
        }
        if (zgui.beginTable("##memory", .{ .column = words_per_row + 1, .flags = .{ .row_bg = true, .sizing = .fixed_fit } })) {
            zgui.tableSetupColumn("Address", .{});
            for (0..words_per_row) |column| {
                var label: [8:0]u8 = undefined;
                const text = std.fmt.bufPrintSentinel(&label, "+{d}", .{column}, 0) catch continue;
                zgui.tableSetupColumn(text, .{});
            }
            zgui.tableHeadersRow();
            for (0..self.rows) |row| {
                zgui.tableNextRow(.{});
                _ = zgui.tableNextColumn();
                var address_text: [16]u8 = undefined;
                zgui.textColored(palette.text_disabled, "{s}", .{model.formatReference(&address_text, self.base + @as(u32, @intCast(row)) * words_per_row)});
                for (0..words_per_row) |column| {
                    _ = zgui.tableNextColumn();
                    self.drawCell(session, @intCast(row * words_per_row + column), held);
                }
            }
            zgui.endTable();
        }

        zgui.separator();
        const selected = self.selection_first != null;
        zgui.beginDisabled(.{ .disabled = !selected or !held });
        if (zgui.button("Data breakpoint", .{})) self.askDataBreakpoint(session);
        zgui.endDisabled();
        zgui.sameLine(.{});
        zgui.setNextItemWidth(110);
        if (zgui.beginCombo("##access", .{ .preview_value = self.access.label() })) {
            inline for (.{ Access.write, Access.read, Access.read_write }) |option| {
                if (zgui.selectable(option.label(), .{ .selected = self.access == option })) self.access = option;
            }
            zgui.endCombo();
        }
        if (self.selection_first) |first| {
            zgui.sameLine(.{});
            const low = @min(first, self.selection_last);
            const high = @max(first, self.selection_last);
            var buffer: [16]u8 = undefined;
            zgui.textColored(palette.text_disabled, "{s} +{d} word(s)", .{ model.formatReference(&buffer, self.base + low), high - low + 1 });
        }
        var removed: ?usize = null;
        for (self.data_breakpoints.items, 0..) |point, index| {
            zgui.pushIntId(@intCast(index));
            defer zgui.popId();
            if (zgui.smallButton("x")) removed = index;
            zgui.sameLine(.{});
            zgui.textUnformatted(point.description);
            zgui.sameLine(.{});
            zgui.textColored(palette.text_disabled, "[{s}]", .{point.access.label()});
        }
        if (removed) |index| {
            const point = self.data_breakpoints.orderedRemove(index);
            self.gpa.free(point.data_id);
            self.gpa.free(point.description);
            self.data_breakpoints_dirty = true;
        }
    }

    fn drawCell(self: *Panel, session: *Session, index: u32, held: bool) void {
        zgui.pushIntId(@intCast(index));
        defer zgui.popId();
        if (self.editing == index) {
            zgui.setNextItemWidth(56);
            if (self.edit_focus) {
                zgui.setKeyboardFocusHere(0);
                self.edit_focus = false;
            }
            if (zgui.inputText("##edit", .{ .buf = self.edit_buffer[0..], .flags = .{ .enter_returns_true = true, .chars_hexadecimal = true, .auto_select_all = true } })) {
                if (std.fmt.parseInt(u16, std.mem.sliceTo(&self.edit_buffer, 0), 16)) |value| self.write(session, index, value) else |_| {}
                self.editing = null;
            } else if (!zgui.isItemActive() and !self.edit_focus) {
                self.editing = null;
            }
            return;
        }
        if (index >= self.known) {
            zgui.textColored(palette.text_disabled, "????", .{});
            return;
        }
        const value = self.words[index];
        var label: [16:0]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&label, "{x:0>4}", .{value}, 0) catch return;
        const changed = self.has_previous and index < self.known and self.words[index] != self.previous[index];
        if (changed) zgui.pushStyleColor4f(.{ .idx = .text, .c = changed_color });
        const first = self.selection_first;
        const inside = if (first) |start| index >= @min(start, self.selection_last) and index <= @max(start, self.selection_last) else false;
        if (zgui.selectable(text, .{ .selected = inside, .flags = .{ .allow_double_click = true } })) {
            if (zgui.isMouseDoubleClicked(.left)) {
                if (held) {
                    self.editing = index;
                    self.edit_focus = true;
                    @memcpy(self.edit_buffer[0..4], text[0..4]);
                    self.edit_buffer[4] = 0;
                }
            } else if (zgui.isKeyDown(.left_shift) and first != null) {
                self.selection_last = index;
            } else {
                self.selection_first = index;
                self.selection_last = index;
            }
        }
        if (changed) zgui.popStyleColor(.{});
    }
};
