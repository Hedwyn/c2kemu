//! CAN panel: the frames on the buses the board file hands to the UI (`[ui]
//! can`) with their emulated times, decoded with the signal database when the
//! board file has one, and a form sending a frame (raw, or a database message
//! built from signal values) as a node of the bus.
//!
//! @date: 02.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const zgui = @import("zgui");
const kcd = @import("c2kemu").can_kcd;
const model = @import("can_model.zig");
const session_mod = @import("session.zig");
const theme = @import("theme.zig");

const Session = session_mod.Session;
const palette = theme.palette;

/// Frames kept in the log.
const log_rows = 20000;
/// Frames asked per request, and frames between two requests while running.
const request_limit = 2048;
const poll_frames = 6;
const max_signals = 64;

/// A name of the catalog, which ends with a zero byte (see `model.Catalog`).
fn z(name: []const u8) [:0]const u8 {
    return name.ptr[0..name.len :0];
}

pub const Panel = struct {
    gpa: std.mem.Allocator,
    rows: model.Rows,
    groups: model.Groups = .{},
    catalog: ?model.Catalog = null,
    answers: std.ArrayList(session_mod.Answer) = .empty,
    /// Indices into `rows` that pass the filter, rebuilt when rows or filter change.
    shown: std.ArrayList(u32) = .empty,
    shown_generation: u64 = std.math.maxInt(u64),
    shown_filter_hash: u64 = 0,
    filter: model.Filter = .{},
    paused: bool = false,
    list_tag: u32 = 0,
    frames_tag: u32 = 0,
    next_tag: u32 = 1,
    asked: bool = false,
    /// The emulator answered the list of buses of the current run (with buses, none, or a refusal).
    listed: bool = false,
    waiting: bool = false,
    run_seen: u64 = std.math.maxInt(u64),
    /// First frame number not received yet.
    next_seq: u64 = 0,
    lost: u64 = 0,
    pumps: u32 = 0,
    message: [96]u8 = undefined,
    message_len: u8 = 0,
    // Send form.
    send_bus: usize = 0,
    /// 0: raw frame; n: message n - 1 of the bus.
    send_message: usize = 0,
    raw_id: [12:0]u8 = std.mem.zeroes([12:0]u8),
    raw_data: [130:0]u8 = std.mem.zeroes([130:0]u8),
    raw_extended: bool = false,
    values: [max_signals]f64 = @splat(0),

    pub fn init(gpa: std.mem.Allocator) !Panel {
        return .{ .gpa = gpa, .rows = try .init(gpa, log_rows) };
    }

    pub fn deinit(self: *Panel) void {
        self.rows.deinit(self.gpa);
        self.groups.deinit(self.gpa);
        if (self.catalog) |*catalog| catalog.deinit();
        self.answers.deinit(self.gpa);
        self.shown.deinit(self.gpa);
    }

    fn newTag(self: *Panel) u32 {
        const tag = session_mod.debugTag(.can, self.next_tag);
        self.next_tag +%= 1;
        return tag;
    }

    fn setMessage(self: *Panel, text: []const u8) void {
        const size = @min(text.len, self.message.len);
        @memcpy(self.message[0..size], text[0..size]);
        self.message_len = @intCast(size);
    }

    fn reset(self: *Panel) void {
        self.rows.clear();
        self.groups.clear();
        if (self.catalog) |*catalog| catalog.deinit();
        self.catalog = null;
        self.asked = false;
        self.listed = false;
        self.waiting = false;
        self.next_seq = 0;
        self.lost = 0;
        self.message_len = 0;
        self.send_bus = 0;
        self.send_message = 0;
    }

    /// Once per frame: answers, the list of buses of a new run, and the next
    /// request for frames.
    pub fn pump(self: *Panel, session: *Session, snapshot: *const session_mod.Snapshot) void {
        self.answers.clearRetainingCapacity();
        session.takeAnswers(&self.answers, .{ .debug = .can });
        defer for (self.answers.items) |reply| session.freeAnswer(reply);
        var run: u64 = 0;
        {
            session.data.lock();
            defer session.data.unlock();
            run = session.data.run_generation;
        }
        if (run != self.run_seen) {
            self.run_seen = run;
            self.reset();
        }
        for (self.answers.items) |reply| {
            if (reply.tag == self.frames_tag) self.waiting = false;
            if (reply.tag == self.list_tag) self.listed = true;
            if (!reply.ok) {
                // The emulator lists no CAN bus when the board file has none: not an error to show.
                if (reply.tag != self.list_tag) self.setMessage(reply.text);
                continue;
            }
            if (reply.tag == self.list_tag) {
                if (self.catalog) |*old| old.deinit();
                self.catalog = model.parseList(self.gpa, reply.text);
            } else if (reply.tag == self.frames_tag) {
                if (model.parseFrames(self.gpa, reply.text, &self.rows, &self.groups)) |batch| {
                    self.next_seq = batch.next;
                    self.lost += batch.lost;
                }
            }
        }
        const linked = snapshot.state == .held or snapshot.state == .running;
        if (!linked) return;
        if (!self.asked) {
            self.asked = true;
            self.list_tag = self.newTag();
            session.call("c2k/can/list", null, self.list_tag);
            return;
        }
        if (self.catalog == null or self.paused or self.waiting) return;
        self.pumps +%= 1;
        // A running emulator is polled every few frames; a halted one once per frame we get.
        if (snapshot.state == .running and self.pumps % poll_frames != 0) return;
        self.waiting = true;
        self.frames_tag = self.newTag();
        session.call("c2k/can/frames", .{ .since = self.next_seq, .limit = request_limit }, self.frames_tag);
    }

    fn filterHash(self: *const Panel) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.sliceTo(&self.filter.text, 0));
        hasher.update(&.{ if (self.filter.direction) |direction| @intFromEnum(direction) + 1 else 0, if (self.filter.bus) |bus| bus + 1 else 0 });
        return hasher.final();
    }

    fn refreshShown(self: *Panel) void {
        const hash = self.filterHash();
        if (self.shown_generation == self.groups.generation and self.shown_filter_hash == hash) return;
        self.shown_generation = self.groups.generation;
        self.shown_filter_hash = hash;
        self.shown.clearRetainingCapacity();
        const known: ?*const model.Catalog = if (self.catalog) |*catalog| catalog else null;
        for (self.groups.items.items, 0..) |group, index| {
            if (self.filter.matches(known, &group.last)) self.shown.append(self.gpa, @intCast(index)) catch return;
        }
    }

    pub fn draw(self: *Panel, session: *Session) void {
        const catalog = &(self.catalog orelse {
            zgui.textColored(palette.text_disabled, "No CAN bus (no run, or no `can` key in the [ui] section of the board file)", .{});
            return;
        });
        self.drawToolbar(catalog);
        const send_height = zgui.getFrameHeightWithSpacing() * 4 + 8;
        if (zgui.beginChild("##can_log", .{ .h = -send_height })) self.drawLog(catalog);
        zgui.endChild();
        zgui.separator();
        self.drawSend(session, catalog);
    }

    fn drawToolbar(self: *Panel, catalog: *const model.Catalog) void {
        if (zgui.button(if (self.paused) "Resume" else "Pause", .{})) self.paused = !self.paused;
        zgui.sameLine(.{});
        if (zgui.button("Clear", .{})) {
            self.rows.clear();
            self.groups.clear();
            self.lost = 0;
        }
        zgui.sameLine(.{});
        zgui.setNextItemWidth(140);
        _ = zgui.inputTextWithHint("##can_filter", .{ .hint = "filter: id or name", .buf = self.filter.text[0..] });
        zgui.sameLine(.{});
        zgui.setNextItemWidth(70);
        if (zgui.beginCombo("##can_direction", .{ .preview_value = if (self.filter.direction) |direction| @tagName(direction) else "all" })) {
            if (zgui.selectable("all", .{ .selected = self.filter.direction == null })) self.filter.direction = null;
            if (zgui.selectable("rx", .{ .selected = self.filter.direction == .rx })) self.filter.direction = .rx;
            if (zgui.selectable("tx", .{ .selected = self.filter.direction == .tx })) self.filter.direction = .tx;
            zgui.endCombo();
        }
        if (catalog.buses.len > 1) {
            zgui.sameLine(.{});
            zgui.setNextItemWidth(90);
            const preview = if (self.filter.bus) |bus| catalog.buses[@min(bus, catalog.buses.len - 1)].name else "all buses";
            if (zgui.beginCombo("##can_bus", .{ .preview_value = z(preview) })) {
                if (zgui.selectable("all buses", .{ .selected = self.filter.bus == null })) self.filter.bus = null;
                for (catalog.buses, 0..) |bus, index| {
                    zgui.pushIntId(@intCast(index));
                    defer zgui.popId();
                    if (zgui.selectable(z(bus.name), .{ .selected = self.filter.bus == @as(u8, @intCast(index)) })) self.filter.bus = @intCast(index);
                }
                zgui.endCombo();
            }
        }
        zgui.sameLine(.{});
        zgui.textColored(palette.text_disabled, "{d} ids", .{self.groups.items.items.len});
        if (self.lost != 0) {
            zgui.sameLine(.{});
            zgui.textColored(palette.fault, "{d} lost", .{self.lost});
        }
        if (self.message_len > 0) zgui.textColored(palette.fault, "{s}", .{self.message[0..self.message_len]});
    }

    fn drawLog(self: *Panel, catalog: *const model.Catalog) void {
        self.refreshShown();
        if (!zgui.beginTable("##can_frames", .{ .column = 9, .flags = .{ .row_bg = true, .scroll_y = true, .resizable = true, .sizing = .fixed_fit } })) return;
        defer zgui.endTable();
        zgui.tableSetupScrollFreeze(0, 1);
        zgui.tableSetupColumn("Time (ms)", .{ .init_width_or_height = 110 });
        zgui.tableSetupColumn("Bus", .{ .init_width_or_height = 60 });
        zgui.tableSetupColumn("Dir", .{ .init_width_or_height = 36 });
        zgui.tableSetupColumn("ID", .{ .init_width_or_height = 90 });
        zgui.tableSetupColumn("Len", .{ .init_width_or_height = 32 });
        zgui.tableSetupColumn("Data", .{ .init_width_or_height = 210 });
        zgui.tableSetupColumn("Count", .{ .init_width_or_height = 60 });
        zgui.tableSetupColumn("Period (ms)", .{ .init_width_or_height = 80 });
        zgui.tableSetupColumn("Decoded", .{ .init_width_or_height = 300 });
        zgui.tableHeadersRow();
        // Expanded groups make rows of unequal number: no clipping, but their frames are capped.
        for (self.shown.items) |group_index| {
            const group = &self.groups.items.items[group_index];
            self.drawGroup(catalog, group, group_index);
            if (group.expanded) self.drawFrames(catalog, group);
        }
    }

    fn rowColor(row: *const model.Row) [4]f32 {
        return if (!row.acked) palette.fault else if (row.direction == .tx) palette.accent else palette.text;
    }

    fn drawGroup(self: *Panel, catalog: *const model.Catalog, group: *model.Group, index: usize) void {
        _ = self;
        const row = &group.last;
        var buffer: [320]u8 = undefined;
        zgui.pushStyleColor4f(.{ .idx = .text, .c = rowColor(row) });
        defer zgui.popStyleColor(.{});
        zgui.pushIntId(@intCast(index));
        defer zgui.popId();
        zgui.tableNextRow(.{});
        _ = zgui.tableNextColumn();
        if (zgui.smallButton(if (group.expanded) "v" else ">")) group.expanded = !group.expanded;
        zgui.sameLine(.{});
        zgui.text("{d:.3}", .{@as(f64, @floatFromInt(row.ps)) / 1e9});
        _ = zgui.tableNextColumn();
        zgui.textUnformatted(if (row.bus < catalog.buses.len) catalog.buses[row.bus].name else "?");
        _ = zgui.tableNextColumn();
        zgui.textUnformatted(@tagName(row.direction));
        _ = zgui.tableNextColumn();
        zgui.textUnformatted(model.formatId(buffer[0..16], row));
        _ = zgui.tableNextColumn();
        zgui.text("{d}", .{row.len});
        _ = zgui.tableNextColumn();
        zgui.textUnformatted(model.formatData(buffer[16..208], row));
        _ = zgui.tableNextColumn();
        zgui.text("{d}", .{group.count});
        _ = zgui.tableNextColumn();
        if (group.periodPs()) |period| zgui.text("{d:.3}", .{@as(f64, @floatFromInt(period)) / 1e9}) else zgui.textUnformatted("-");
        _ = zgui.tableNextColumn();
        zgui.textUnformatted(if (row.acked) model.decode(buffer[208..320], catalog, row) else "no acknowledge");
    }

    /// The frames of an expanded group still in the ring, newest first.
    fn drawFrames(self: *Panel, catalog: *const model.Catalog, group: *const model.Group) void {
        const limit = 200;
        var shown: usize = 0;
        var index = self.rows.count;
        while (index > 0 and shown < limit) {
            index -= 1;
            const row = self.rows.at(index);
            if (!group.contains(row)) continue;
            shown += 1;
            var buffer: [320]u8 = undefined;
            zgui.pushStyleColor4f(.{ .idx = .text, .c = rowColor(row) });
            defer zgui.popStyleColor(.{});
            zgui.tableNextRow(.{});
            _ = zgui.tableNextColumn();
            zgui.indent(.{ .indent_w = 24 });
            zgui.text("{d:.3}", .{@as(f64, @floatFromInt(row.ps)) / 1e9});
            zgui.unindent(.{ .indent_w = 24 });
            _ = zgui.tableNextColumn();
            _ = zgui.tableNextColumn();
            zgui.textUnformatted(@tagName(row.direction));
            _ = zgui.tableNextColumn();
            _ = zgui.tableNextColumn();
            zgui.text("{d}", .{row.len});
            _ = zgui.tableNextColumn();
            zgui.textUnformatted(model.formatData(buffer[16..208], row));
            _ = zgui.tableNextColumn();
            _ = zgui.tableNextColumn();
            _ = zgui.tableNextColumn();
            zgui.textUnformatted(if (row.acked) model.decode(buffer[208..320], catalog, row) else "no acknowledge");
        }
        if (shown == limit) {
            zgui.tableNextRow(.{});
            _ = zgui.tableNextColumn();
            zgui.textColored(palette.text_disabled, "  last {d} frames", .{limit});
        }
    }

    fn drawSend(self: *Panel, session: *Session, catalog: *const model.Catalog) void {
        const bus_count = catalog.buses.len;
        if (bus_count == 0) return;
        self.send_bus = @min(self.send_bus, bus_count - 1);
        const bus = &catalog.buses[self.send_bus];
        zgui.textUnformatted("Send");
        zgui.sameLine(.{});
        if (bus_count > 1) {
            zgui.setNextItemWidth(90);
            if (zgui.beginCombo("##send_bus", .{ .preview_value = z(bus.name) })) {
                for (catalog.buses, 0..) |entry, index| {
                    zgui.pushIntId(@intCast(index));
                    defer zgui.popId();
                    if (zgui.selectable(z(entry.name), .{ .selected = index == self.send_bus })) {
                        self.send_bus = index;
                        self.send_message = 0;
                    }
                }
                zgui.endCombo();
            }
            zgui.sameLine(.{});
        }
        self.send_message = @min(self.send_message, bus.messages.len);
        zgui.setNextItemWidth(160);
        const preview: [:0]const u8 = if (self.send_message == 0) "raw frame" else z(bus.messages[self.send_message - 1].name);
        if (zgui.beginCombo("##send_message", .{ .preview_value = preview })) {
            if (zgui.selectable("raw frame", .{ .selected = self.send_message == 0 })) self.send_message = 0;
            for (bus.messages, 0..) |message, index| {
                zgui.pushIntId(@intCast(index));
                defer zgui.popId();
                if (zgui.selectable(z(message.name), .{ .selected = self.send_message == index + 1 })) {
                    self.send_message = index + 1;
                    for (self.values[0..message.signals.len], message.signals) |*value, signal| value.* = signal.physical(0);
                }
            }
            zgui.endCombo();
        }
        zgui.sameLine(.{});
        if (self.send_message == 0) {
            self.drawRawForm(session, bus.name);
        } else {
            self.drawMessageForm(session, bus.name, &bus.messages[self.send_message - 1]);
        }
    }

    fn drawRawForm(self: *Panel, session: *Session, bus_name: []const u8) void {
        zgui.setNextItemWidth(90);
        _ = zgui.inputTextWithHint("##raw_id", .{ .hint = "id (hex)", .buf = self.raw_id[0..] });
        zgui.sameLine(.{});
        _ = zgui.checkbox("ext", .{ .v = &self.raw_extended });
        zgui.sameLine(.{});
        zgui.setNextItemWidth(-70);
        _ = zgui.inputTextWithHint("##raw_data", .{ .hint = "data (hex, up to 8 bytes)", .buf = self.raw_data[0..] });
        zgui.sameLine(.{});
        const id = std.fmt.parseInt(u32, std.mem.sliceTo(&self.raw_id, 0), 16) catch null;
        zgui.beginDisabled(.{ .disabled = id == null });
        defer zgui.endDisabled();
        if (zgui.button("Send", .{})) {
            var compact: [130]u8 = undefined;
            var size: usize = 0;
            for (std.mem.sliceTo(&self.raw_data, 0)) |char| {
                if (char == ' ') continue;
                compact[size] = char;
                size += 1;
            }
            session.call("c2k/can/send", .{ .bus = bus_name, .id = id.?, .extended = self.raw_extended, .data = compact[0..size] }, self.newTag());
        }
    }

    fn drawMessageForm(self: *Panel, session: *Session, bus_name: []const u8, message: *const kcd.Message) void {
        if (zgui.button("Send", .{})) {
            var data: [kcd.max_data_len]u8 = undefined;
            const length = model.compose(message, self.values[0..@min(message.signals.len, max_signals)], &data);
            var hex: [kcd.max_data_len * 2]u8 = undefined;
            for (data[0..length], 0..) |byte, index| _ = std.fmt.bufPrint(hex[index * 2 ..][0..2], "{X:0>2}", .{byte}) catch unreachable;
            session.call("c2k/can/send", .{ .bus = bus_name, .id = message.id, .extended = message.extended, .data = hex[0 .. length * 2] }, self.newTag());
        }
        for (message.signals[0..@min(message.signals.len, max_signals)], 0..) |signal, index| {
            zgui.pushIntId(@intCast(index));
            defer zgui.popId();
            zgui.textUnformatted(z(signal.name));
            zgui.sameLine(.{});
            zgui.setNextItemWidth(130);
            if (signal.labels.len != 0) {
                const current = signal.labelOf(signal.rawOf(self.values[index])) orelse "?";
                var preview: [48:0]u8 = undefined;
                const shown = std.fmt.bufPrintSentinel(&preview, "{s}", .{current}, 0) catch "?";
                if (zgui.beginCombo("##value", .{ .preview_value = shown })) {
                    for (signal.labels, 0..) |label, label_index| {
                        zgui.pushIntId(@intCast(label_index));
                        defer zgui.popId();
                        if (zgui.selectable(z(label.name), .{ .selected = signal.rawOf(self.values[index]) == label.value })) {
                            self.values[index] = signal.physical(label.value);
                        }
                    }
                    zgui.endCombo();
                }
            } else {
                _ = zgui.inputDouble("##value", .{ .v = &self.values[index], .cfmt = "%.6g" });
                if (signal.min) |low| self.values[index] = @max(self.values[index], low);
                if (signal.max) |high| self.values[index] = @min(self.values[index], high);
            }
            if (signal.unit.len != 0) {
                zgui.sameLine(.{});
                zgui.textColored(palette.text_disabled, "{s}", .{signal.unit});
            }
            zgui.sameLine(.{});
        }
    }
};
