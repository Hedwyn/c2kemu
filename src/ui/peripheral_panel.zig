//! Peripheral registers panel: the peripheral instances of the device, each
//! expandable to its registers with value, reset value and access, the
//! registers changed since the previous stop highlighted. Values are read at
//! each stop for the instances shown.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const zgui = @import("zgui");
const model = @import("peripheral_model.zig");
const session_mod = @import("session.zig");
const theme = @import("theme.zig");

const Session = session_mod.Session;
const palette = theme.palette;
const changed_color = [4]f32{ 1, 0.65, 0.2, 1 };
const filter_len = 48;

const RequestKind = enum { instances, registers };

const Request = struct {
    kind: RequestKind,
    instance: usize = 0,
    stop: u32 = 0,
};

pub const Panel = struct {
    gpa: std.mem.Allocator,
    requests: std.AutoHashMapUnmanaged(u32, Request) = .empty,
    next_tag: u32 = 1,
    answers: std.ArrayList(session_mod.Answer) = .empty,
    instances: std.ArrayList(model.Instance) = .empty,
    instances_asked: bool = false,
    run_seen: u64 = std.math.maxInt(u64),
    /// Instance opened as soon as it is known (`--peripheral`).
    open_name: ?[]const u8 = null,
    filter: [filter_len:0]u8 = std.mem.zeroes([filter_len:0]u8),
    message: [96]u8 = undefined,
    message_len: u8 = 0,

    pub fn init(gpa: std.mem.Allocator) Panel {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Panel) void {
        model.freeInstances(self.gpa, &self.instances);
        self.instances.deinit(self.gpa);
        self.requests.deinit(self.gpa);
        self.answers.deinit(self.gpa);
    }

    fn track(self: *Panel, request: Request) u32 {
        const tag = session_mod.debugTag(.peripherals, self.next_tag);
        self.next_tag +%= 1;
        self.requests.put(self.gpa, tag, request) catch {};
        return tag;
    }

    fn setMessage(self: *Panel, text: []const u8) void {
        const size = @min(text.len, self.message.len);
        @memcpy(self.message[0..size], text[0..size]);
        self.message_len = @intCast(size);
    }

    /// Once per frame: answers, the instance list, values of the open instances at a new stop.
    pub fn pump(self: *Panel, session: *Session, snapshot: *const session_mod.Snapshot) void {
        self.answers.clearRetainingCapacity();
        session.takeAnswers(&self.answers, .{ .debug = .peripherals });
        defer for (self.answers.items) |reply| session.freeAnswer(reply);
        var run: u64 = 0;
        {
            session.data.lock();
            defer session.data.unlock();
            run = session.data.run_generation;
        }
        if (run != self.run_seen) {
            self.run_seen = run;
            model.freeInstances(self.gpa, &self.instances);
            self.requests.clearRetainingCapacity();
            self.instances_asked = false;
        }
        for (self.answers.items) |reply| {
            const found = (self.requests.fetchRemove(reply.tag) orelse continue).value;
            if (!reply.ok) {
                self.setMessage(reply.text);
                continue;
            }
            switch (found.kind) {
                .instances => {
                    model.parseInstances(self.gpa, reply.text, &self.instances);
                    if (self.open_name) |name| for (self.instances.items) |*instance| {
                        if (std.ascii.eqlIgnoreCase(instance.name, name)) instance.open = true;
                    };
                },
                .registers => if (found.instance < self.instances.items.len) {
                    model.parseRegisters(self.gpa, reply.text, &self.instances.items[found.instance], found.stop);
                },
            }
        }
        const linked = snapshot.state == .held or snapshot.state == .running;
        if (!linked) return;
        if (!self.instances_asked) {
            self.instances_asked = true;
            session.call("c2k/peripherals", null, self.track(.{ .kind = .instances }));
        }
        if (snapshot.state != .held) return;
        for (self.instances.items, 0..) |*instance, index| {
            if (!instance.open or instance.asked_stop == snapshot.stops) continue;
            instance.asked_stop = snapshot.stops;
            session.call("c2k/peripheralRegisters", .{ .instance = instance.name }, self.track(.{ .kind = .registers, .instance = index, .stop = snapshot.stops }));
        }
    }

    pub fn draw(self: *Panel) void {
        zgui.setNextItemWidth(160);
        _ = zgui.inputTextWithHint("##periph_filter", .{ .hint = "filter (instance)", .buf = self.filter[0..] });
        if (self.message_len > 0) {
            zgui.sameLine(.{});
            zgui.textColored(palette.fault, "{s}", .{self.message[0..self.message_len]});
        }
        if (self.instances.items.len == 0) {
            zgui.textColored(palette.text_disabled, "No peripherals (no run)", .{});
            return;
        }
        const filter = std.mem.sliceTo(&self.filter, 0);
        if (!zgui.beginChild("##periph_list", .{})) {
            zgui.endChild();
            return;
        }
        defer zgui.endChild();
        var index: usize = 0;
        while (index < self.instances.items.len) {
            // One tree node per peripheral kind, holding its instances.
            const kind = self.instances.items[index].peripheral;
            var end = index;
            while (end < self.instances.items.len and std.mem.eql(u8, self.instances.items[end].peripheral, kind)) end += 1;
            defer index = end;
            if (!anyMatch(self.instances.items[index..end], filter)) continue;
            var label: [96:0]u8 = undefined;
            const kind_text = std.fmt.bufPrintSentinel(&label, "{s}", .{kind}, 0) catch continue;
            if (self.open_name != null and anyOpen(self.instances.items[index..end])) zgui.setNextItemOpen(.{ .is_open = true, .cond = .once });
            if (!zgui.treeNode(kind_text)) {
                for (self.instances.items[index..end]) |*instance| instance.open = false;
                continue;
            }
            defer zgui.treePop();
            for (self.instances.items[index..end]) |*instance| self.drawInstance(instance, filter);
        }
    }

    fn anyOpen(list: []const model.Instance) bool {
        for (list) |instance| if (instance.open) return true;
        return false;
    }

    fn anyMatch(list: []const model.Instance, filter: []const u8) bool {
        if (filter.len == 0) return true;
        for (list) |instance| if (std.ascii.findIgnoreCase(instance.name, filter) != null) return true;
        return false;
    }

    fn drawInstance(self: *Panel, instance: *model.Instance, filter: []const u8) void {
        _ = self;
        if (filter.len > 0 and std.ascii.findIgnoreCase(instance.name, filter) == null) {
            instance.open = false;
            return;
        }
        var label: [128:0]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&label, "{s}  {s}", .{ instance.name, instance.base }, 0) catch return;
        if (instance.open) zgui.setNextItemOpen(.{ .is_open = true, .cond = .once });
        instance.open = zgui.treeNode(text);
        if (!instance.open) return;
        defer zgui.treePop();
        if (instance.registers.items.len == 0) {
            zgui.textColored(palette.text_disabled, "reading...", .{});
            return;
        }
        var table_id: [64:0]u8 = undefined;
        const id = std.fmt.bufPrintSentinel(&table_id, "##regs_{s}", .{instance.name}, 0) catch return;
        if (!zgui.beginTable(id, .{ .column = 5, .flags = .{ .row_bg = true, .sizing = .fixed_fit } })) return;
        defer zgui.endTable();
        zgui.tableSetupColumn("Register", .{});
        zgui.tableSetupColumn("Address", .{});
        zgui.tableSetupColumn("Value", .{});
        zgui.tableSetupColumn("Reset", .{});
        zgui.tableSetupColumn("Access", .{});
        zgui.tableHeadersRow();
        for (instance.registers.items) |register| {
            zgui.tableNextRow(.{});
            const digits: usize = if (register.width == 32) 8 else 4;
            _ = zgui.tableNextColumn();
            zgui.textUnformatted(register.name);
            _ = zgui.tableNextColumn();
            zgui.textColored(palette.text_disabled, "{s}", .{register.address});
            _ = zgui.tableNextColumn();
            if (register.value) |value| {
                const changed = register.changed();
                if (changed) zgui.pushStyleColor4f(.{ .idx = .text, .c = changed_color });
                var buffer: [16]u8 = undefined;
                zgui.textUnformatted(hex(&buffer, value, digits));
                if (changed) zgui.popStyleColor(.{});
                if (changed and zgui.isItemHovered(.{})) if (register.previous) |before| {
                    if (zgui.beginTooltip()) {
                        var before_buffer: [16]u8 = undefined;
                        zgui.text("was 0x{s}", .{hex(&before_buffer, before, digits)});
                        zgui.endTooltip();
                    }
                };
            } else {
                zgui.textColored(palette.text_disabled, "unreadable", .{});
            }
            _ = zgui.tableNextColumn();
            var reset_buffer: [16]u8 = undefined;
            zgui.textColored(palette.text_disabled, "{s}", .{hex(&reset_buffer, register.reset, digits)});
            _ = zgui.tableNextColumn();
            zgui.textColored(palette.text_disabled, "{s}", .{model.accessNote(register)});
        }
    }

    fn hex(buffer: *[16]u8, value: u32, digits: usize) []const u8 {
        return std.fmt.bufPrint(buffer, "{x:0>[1]}", .{ value, digits }) catch "";
    }
};
