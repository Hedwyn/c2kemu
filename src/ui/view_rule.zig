//! How a source is shown: visualizer, number format, unit, linear scale and
//! offset, color, plot group and sampling mode. Shared by the plot panel and
//! the watch panel. A watch is written as text, `expression [visualizer: options]`
//! (grammar in `docs/reference/view-rules.md`), and `parse` / `write` convert
//! between that text and a `ViewRule`.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

pub const unit_len = 8;
pub const group_len = 24;
pub const sample_len = 48;
pub const max_fields = 16;
pub const field_name_len = 20;

/// What a watch row shows.
pub const Visualizer = enum {
    /// Members or elements listed under the row (default).
    tree,
    /// One row: value with its format, unit and scale, nothing to expand.
    value,
    /// An integer split into named bit fields.
    bits,
    /// An integer shown as a name from a table.
    names,
    /// An array drawn as a curve.
    curve,
    /// The recent history of a sampled value drawn in the row.
    spark,
    /// Streamed into a plot of the plot panel.
    plot,
};

pub const Format = enum { auto, hex, dec, bin, float, char };

/// A bit field (`low`..`high`) of a `bits` rule, or a table entry (`low` is the number) of a `names` rule.
pub const Field = struct {
    name: [field_name_len:0]u8 = std.mem.zeroes([field_name_len:0]u8),
    low: i64 = 0,
    high: i64 = 0,

    pub fn nameText(self: *const Field) []const u8 {
        return std.mem.sliceTo(&self.name, 0);
    }
};

pub const ViewRule = struct {
    visualizer: Visualizer = .tree,
    format: Format = .auto,
    /// Shown value = raw value * `scale` + `offset`.
    scale: f64 = 1,
    offset: f64 = 0,
    unit: [unit_len:0]u8 = std.mem.zeroes([unit_len:0]u8),
    /// Null: the plot picks one.
    color: ?[4]f32 = null,
    /// `plot`: name of the plot that takes the trace; empty for the last one of the right kind.
    group: [group_len:0]u8 = std.mem.zeroes([group_len:0]u8),
    /// Sampling of a live watch: empty for the stops only, `boundary` for every run slice, otherwise the symbol
    /// or address the emulator samples at.
    sample: [sample_len:0]u8 = std.mem.zeroes([sample_len:0]u8),
    fields: [max_fields]Field = @splat(.{}),
    field_count: u8 = 0,

    pub fn unitText(self: *const ViewRule) []const u8 {
        return std.mem.sliceTo(&self.unit, 0);
    }

    pub fn groupText(self: *const ViewRule) []const u8 {
        return std.mem.sliceTo(&self.group, 0);
    }

    pub fn sampleText(self: *const ViewRule) []const u8 {
        return std.mem.sliceTo(&self.sample, 0);
    }

    pub fn shown(self: *const ViewRule, raw: f64) f64 {
        return raw * self.scale + self.offset;
    }

    /// True when the watch is sampled during the run rather than read at stops.
    pub fn live(self: *const ViewRule) bool {
        return self.sampleText().len != 0 or self.visualizer == .plot or self.visualizer == .spark;
    }

    /// Sampling the emulator is asked for: the rule's, `boundary` when only the visualizer needs samples.
    pub fn samplingText(self: *const ViewRule) []const u8 {
        const text = self.sampleText();
        return if (text.len == 0) "boundary" else text;
    }

    pub fn fieldList(self: *const ViewRule) []const Field {
        return self.fields[0..self.field_count];
    }
};

pub const ParseError = error{
    UnknownVisualizer,
    UnknownOption,
    BadNumber,
    BadColor,
    TooLong,
    TooManyFields,
    Unterminated,
    EmptyExpression,
};

pub const Parsed = struct {
    expression: []const u8,
    rule: ViewRule,
};

/// Short text of an error, for the watch row.
pub fn errorText(err: ParseError) []const u8 {
    return switch (err) {
        error.UnknownVisualizer => "unknown visualizer",
        error.UnknownOption => "unknown option",
        error.BadNumber => "bad number",
        error.BadColor => "color is #rrggbb",
        error.TooLong => "text too long",
        error.TooManyFields => "too many fields",
        error.Unterminated => "missing ]",
        error.EmptyExpression => "empty expression",
    };
}

/// Splits `text` into the expression and its rule. The rule is the trailing `[...]` group set off by a space
/// whose first word is a visualizer (`a[3]` is an index, `a [plot]` a rule). Text without a rule is a value
/// watch of the whole text.
pub fn parse(text: []const u8) ParseError!Parsed {
    const trimmed = std.mem.trim(u8, text, " \t");
    var rule: ViewRule = .{};
    const start = ruleStart(trimmed) orelse {
        if (trimmed.len == 0) return error.EmptyExpression;
        return .{ .expression = trimmed, .rule = rule };
    };
    if (trimmed[trimmed.len - 1] != ']') return error.Unterminated;
    const expression = std.mem.trimEnd(u8, trimmed[0..start], " \t");
    if (expression.len == 0) return error.EmptyExpression;
    const inner = trimmed[start + 1 .. trimmed.len - 1];
    const colon = std.mem.indexOfScalar(u8, inner, ':');
    const name = std.mem.trim(u8, if (colon) |at| inner[0..at] else inner, " \t");
    rule.visualizer = std.meta.stringToEnum(Visualizer, name) orelse return error.UnknownVisualizer;
    if (colon) |at| {
        var options = std.mem.splitScalar(u8, inner[at + 1 ..], ',');
        while (options.next()) |option| try apply(&rule, std.mem.trim(u8, option, " \t"));
    }
    return .{ .expression = expression, .rule = rule };
}

/// Index of the `[` that opens the rule of `text`, if it has one.
fn ruleStart(text: []const u8) ?usize {
    const open = std.mem.lastIndexOfScalar(u8, text, '[') orelse return null;
    if (open == 0 or (text[open - 1] != ' ' and text[open - 1] != '\t')) return null;
    var rest = text[open + 1 ..];
    rest = std.mem.trimStart(u8, rest, " \t");
    const end = std.mem.indexOfAny(u8, rest, ":] \t") orelse rest.len;
    if (std.meta.stringToEnum(Visualizer, rest[0..end]) == null) return null;
    return open;
}

fn apply(rule: *ViewRule, option: []const u8) ParseError!void {
    if (option.len == 0) return;
    const equals = std.mem.indexOfScalar(u8, option, '=') orelse return error.UnknownOption;
    const key = std.mem.trim(u8, option[0..equals], " \t");
    const value = std.mem.trim(u8, option[equals + 1 ..], " \t");
    if (std.mem.eql(u8, key, "unit")) return copyText(&rule.unit, value);
    if (std.mem.eql(u8, key, "group")) return copyText(&rule.group, value);
    if (std.mem.eql(u8, key, "sample")) return copyText(&rule.sample, value);
    if (std.mem.eql(u8, key, "scale")) {
        rule.scale = std.fmt.parseFloat(f64, value) catch return error.BadNumber;
        return;
    }
    if (std.mem.eql(u8, key, "offset")) {
        rule.offset = std.fmt.parseFloat(f64, value) catch return error.BadNumber;
        return;
    }
    if (std.mem.eql(u8, key, "format")) {
        rule.format = std.meta.stringToEnum(Format, value) orelse return error.UnknownOption;
        return;
    }
    if (std.mem.eql(u8, key, "color")) {
        rule.color = try parseColor(value);
        return;
    }
    switch (rule.visualizer) {
        .bits => {
            // `name=low` or `name=low..high`.
            var field: Field = .{};
            try copyText(&field.name, key);
            if (std.mem.indexOf(u8, value, "..")) |dots| {
                field.low = std.fmt.parseInt(i64, value[0..dots], 0) catch return error.BadNumber;
                field.high = std.fmt.parseInt(i64, value[dots + 2 ..], 0) catch return error.BadNumber;
            } else {
                field.low = std.fmt.parseInt(i64, value, 0) catch return error.BadNumber;
                field.high = field.low;
            }
            if (field.low < 0 or field.high < field.low or field.high > 63) return error.BadNumber;
            try addField(rule, field);
        },
        .names => {
            // `number=name`.
            var field: Field = .{};
            try copyText(&field.name, value);
            field.low = std.fmt.parseInt(i64, key, 0) catch return error.UnknownOption;
            field.high = field.low;
            try addField(rule, field);
        },
        else => return error.UnknownOption,
    }
}

fn addField(rule: *ViewRule, field: Field) ParseError!void {
    if (rule.field_count == max_fields) return error.TooManyFields;
    rule.fields[rule.field_count] = field;
    rule.field_count += 1;
}

fn copyText(destination: anytype, text: []const u8) ParseError!void {
    if (text.len >= destination.len) return error.TooLong;
    @memset(destination, 0);
    @memcpy(destination[0..text.len], text);
}

fn parseColor(text: []const u8) ParseError![4]f32 {
    if (text.len != 7 or text[0] != '#') return error.BadColor;
    const packed_color = std.fmt.parseInt(u24, text[1..], 16) catch return error.BadColor;
    return .{
        @as(f32, @floatFromInt(packed_color >> 16)) / 255,
        @as(f32, @floatFromInt((packed_color >> 8) & 0xff)) / 255,
        @as(f32, @floatFromInt(packed_color & 0xff)) / 255,
        1,
    };
}

/// Text form of a watch: `parse` of the result gives the same expression and rule. A value rule without options
/// is written as the bare expression.
pub fn write(writer: *std.Io.Writer, expression: []const u8, rule: *const ViewRule) std.Io.Writer.Error!void {
    try writer.writeAll(expression);
    const defaults: ViewRule = .{};
    var first = true;
    const plain = rule.visualizer == .tree and rule.format == .auto and rule.scale == 1 and rule.offset == 0 and
        rule.unitText().len == 0 and rule.color == null and rule.sampleText().len == 0;
    if (plain) return;
    try writer.print(" [{t}", .{rule.visualizer});
    if (rule.format != defaults.format) try writeOption(writer, &first, "format={t}", .{rule.format});
    if (rule.unitText().len != 0) try writeOption(writer, &first, "unit={s}", .{rule.unitText()});
    if (rule.scale != 1) try writeOption(writer, &first, "scale={d}", .{rule.scale});
    if (rule.offset != 0) try writeOption(writer, &first, "offset={d}", .{rule.offset});
    if (rule.color) |color| {
        try writeOption(writer, &first, "color=#{x:0>2}{x:0>2}{x:0>2}", .{
            @as(u8, @intFromFloat(@round(color[0] * 255))),
            @as(u8, @intFromFloat(@round(color[1] * 255))),
            @as(u8, @intFromFloat(@round(color[2] * 255))),
        });
    }
    if (rule.groupText().len != 0) try writeOption(writer, &first, "group={s}", .{rule.groupText()});
    if (rule.sampleText().len != 0) try writeOption(writer, &first, "sample={s}", .{rule.sampleText()});
    for (rule.fieldList()) |*field| switch (rule.visualizer) {
        .bits => if (field.high == field.low)
            try writeOption(writer, &first, "{s}={d}", .{ field.nameText(), field.low })
        else
            try writeOption(writer, &first, "{s}={d}..{d}", .{ field.nameText(), field.low, field.high }),
        else => try writeOption(writer, &first, "{d}={s}", .{ field.low, field.nameText() }),
    };
    try writer.writeAll("]");
}

fn writeOption(writer: *std.Io.Writer, first: *bool, comptime format: []const u8, args: anytype) std.Io.Writer.Error!void {
    try writer.writeAll(if (first.*) ": " else ", ");
    first.* = false;
    try writer.print(format, args);
}

test "shown applies scale then offset" {
    const rule: ViewRule = .{ .scale = 0.01, .offset = -1 };
    try std.testing.expectApproxEqAbs(@as(f64, 1), rule.shown(200), 1e-12);
}

test "a text without rule is an expression" {
    const parsed = try parse("  int_results.value[2]  ");
    try std.testing.expectEqualStrings("int_results.value[2]", parsed.expression);
    try std.testing.expectEqual(Visualizer.tree, parsed.rule.visualizer);
    // An index is not a rule, even when it looks like a name.
    try std.testing.expectEqualStrings("a [b]", (try parse("a [b]")).expression);
}

test "plot rule with options" {
    const parsed = try parse("v_dc [plot: group=bus, unit=V, scale=0.01, sample=isr_end]");
    try std.testing.expectEqualStrings("v_dc", parsed.expression);
    try std.testing.expectEqual(Visualizer.plot, parsed.rule.visualizer);
    try std.testing.expectEqualStrings("bus", parsed.rule.groupText());
    try std.testing.expectEqualStrings("V", parsed.rule.unitText());
    try std.testing.expectEqualStrings("isr_end", parsed.rule.sampleText());
    try std.testing.expectApproxEqAbs(@as(f64, 0.01), parsed.rule.scale, 1e-12);
    try std.testing.expect(parsed.rule.live());
}

test "bit fields and names" {
    const bits = try parse("status [bits: ready=0, mode=4..7]");
    try std.testing.expectEqual(@as(u8, 2), bits.rule.field_count);
    try std.testing.expectEqual(@as(i64, 4), bits.rule.fields[1].low);
    try std.testing.expectEqual(@as(i64, 7), bits.rule.fields[1].high);
    const names = try parse("state [names: 0=IDLE, 1=RUN, 0x2=FAULT]");
    try std.testing.expectEqual(@as(i64, 2), names.rule.fields[2].low);
    try std.testing.expectEqualStrings("FAULT", names.rule.fields[2].nameText());
}

test "errors" {
    try std.testing.expectError(error.EmptyExpression, parse("  "));
    try std.testing.expectError(error.UnknownOption, parse("x [plot: speed=3]"));
    try std.testing.expectError(error.BadNumber, parse("x [plot: scale=big]"));
    try std.testing.expectError(error.BadColor, parse("x [plot: color=red]"));
    try std.testing.expectError(error.Unterminated, parse("x [plot: unit=V] y"));
    try std.testing.expectError(error.BadNumber, parse("x [bits: hi=60..70]"));
}

test "write round trips" {
    const texts = [_][]const u8{
        "int_results.done",
        "v_dc [plot: unit=V, scale=0.01, color=#ff8000, group=bus, sample=isr_end]",
        "status [bits: ready=0, mode=4..7]",
        "state [names: 0=IDLE, 1=RUN]",
        "x [value: format=hex]",
        "x [spark]",
    };
    for (texts) |text| {
        const parsed = try parse(text);
        var buffer: [256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try write(&writer, parsed.expression, &parsed.rule);
        try std.testing.expectEqualStrings(text, writer.buffered());
    }
}
