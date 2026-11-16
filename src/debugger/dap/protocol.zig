//! Debug Adapter Protocol wire format: messages are JSON objects, each
//! preceded by a `Content-Length: <bytes>` header and an empty line. This
//! module frames and unframes them and builds the adapter's responses and
//! events; requests are handled in `server.zig`.
//!
//! @date: 16.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Io = std.Io;
const json = std.json;

/// Largest message accepted from the client.
pub const max_message_bytes: usize = 16 << 20;

pub const ReadError = error{
    /// Header without `Content-Length`, or with an unparsable one.
    InvalidHeader,
    MessageTooLarge,
    /// Stream closed between messages.
    EndOfStream,
} || Io.Reader.Error || std.mem.Allocator.Error;

/// Reads the next message body, allocated with `gpa`.
pub fn readMessage(reader: *Io.Reader, gpa: std.mem.Allocator) ReadError![]u8 {
    var length: ?usize = null;
    var first = true;
    while (true) {
        const line = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => return if (first) error.EndOfStream else error.InvalidHeader,
            error.StreamTooLong => return error.InvalidHeader,
            error.ReadFailed => return error.ReadFailed,
        };
        first = false;
        const text = std.mem.trimEnd(u8, line, "\r\n");
        if (text.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, text, ':') orelse return error.InvalidHeader;
        const name = std.mem.trim(u8, text[0..colon], " ");
        if (!std.ascii.eqlIgnoreCase(name, "Content-Length")) continue;
        const value = std.mem.trim(u8, text[colon + 1 ..], " ");
        length = std.fmt.parseInt(usize, value, 10) catch return error.InvalidHeader;
    }
    const len = length orelse return error.InvalidHeader;
    if (len > max_message_bytes) return error.MessageTooLarge;
    return reader.readAllocAll(gpa, len) catch |err| switch (err) {
        error.EndOfStream => error.InvalidHeader,
        else => |e| e,
    };
}

/// Writes `body` as one message and flushes.
pub fn writeMessage(writer: *Io.Writer, body: []const u8) Io.Writer.Error!void {
    try writer.print("Content-Length: {d}\r\n\r\n", .{body.len});
    try writer.writeAll(body);
    try writer.flush();
}

/// Request from the client.
pub const Request = struct {
    seq: i64,
    command: []const u8,
    /// Null when the request has none.
    arguments: ?json.Value,

    /// `value` is a parsed message; null when it is not a request.
    pub fn of(value: json.Value) ?Request {
        if (value != .object) return null;
        const object = value.object;
        const kind = object.get("type") orelse return null;
        if (kind != .string or !std.mem.eql(u8, kind.string, "request")) return null;
        const seq = object.get("seq") orelse return null;
        const command = object.get("command") orelse return null;
        if (seq != .integer or command != .string) return null;
        return .{ .seq = seq.integer, .command = command.string, .arguments = object.get("arguments") };
    }

    /// Typed view of the arguments; unknown fields are ignored. Allocations
    /// go to `arena`.
    pub fn parseArguments(self: Request, comptime T: type, arena: std.mem.Allocator) json.ParseFromValueError!T {
        const value = self.arguments orelse json.Value{ .object = .empty };
        return json.parseFromValueLeaky(T, arena, value, .{ .ignore_unknown_fields = true });
    }
};

/// Writes the response to `request` (JSON, unframed) to `out`. `body` is
/// left out when null or on failure.
pub fn encodeResponse(out: *Io.Writer, seq: u32, request: Request, outcome: Outcome, body: anytype) Io.Writer.Error!void {
    var s: json.Stringify = .{ .writer = out, .options = .{ .emit_null_optional_fields = false } };
    try s.beginObject();
    try s.objectField("seq");
    try s.write(seq);
    try s.objectField("type");
    try s.write("response");
    try s.objectField("request_seq");
    try s.write(request.seq);
    try s.objectField("success");
    try s.write(outcome == .success);
    try s.objectField("command");
    try s.write(request.command);
    switch (outcome) {
        .success => {},
        .failure => |message| {
            try s.objectField("message");
            try s.write(message);
            try s.objectField("body");
            try s.write(.{ .@"error" = .{ .id = 1, .format = message, .showUser = true } });
        },
    }
    if (@TypeOf(body) != @TypeOf(null) and outcome == .success) {
        try s.objectField("body");
        try s.write(body);
    }
    try s.endObject();
}

/// Writes an event (JSON, unframed) to `out`. `body` is left out when null.
pub fn encodeEvent(out: *Io.Writer, seq: u32, event: []const u8, body: anytype) Io.Writer.Error!void {
    var s: json.Stringify = .{ .writer = out, .options = .{ .emit_null_optional_fields = false } };
    try s.beginObject();
    try s.objectField("seq");
    try s.write(seq);
    try s.objectField("type");
    try s.write("event");
    try s.objectField("event");
    try s.write(event);
    if (@TypeOf(body) != @TypeOf(null)) {
        try s.objectField("body");
        try s.write(body);
    }
    try s.endObject();
}

pub const Outcome = union(enum) {
    success,
    /// Error message shown to the user.
    failure: []const u8,
};

// Tests.

const testing = std.testing;

test "framing: header case and extra headers, back-to-back messages" {
    var input: Io.Reader = .fixed("Content-Length: 2\r\n\r\n{}content-length:7\r\nContent-Type: x\r\n\r\n{\"a\":1}");
    const first = try readMessage(&input, testing.allocator);
    defer testing.allocator.free(first);
    try testing.expectEqualStrings("{}", first);
    const second = try readMessage(&input, testing.allocator);
    defer testing.allocator.free(second);
    try testing.expectEqualStrings("{\"a\":1}", second);
    try testing.expectError(error.EndOfStream, readMessage(&input, testing.allocator));
}

test "framing: missing length and truncated body" {
    var no_length: Io.Reader = .fixed("Content-Type: x\r\n\r\n{}");
    try testing.expectError(error.InvalidHeader, readMessage(&no_length, testing.allocator));
    var truncated: Io.Reader = .fixed("Content-Length: 10\r\n\r\n{}");
    try testing.expectError(error.InvalidHeader, readMessage(&truncated, testing.allocator));
}

test "request, response and event encoding" {
    const parsed = try json.parseFromSlice(json.Value, testing.allocator,
        \\{"seq":3,"type":"request","command":"launch","arguments":{"program":"a.out","extra":true}}
    , .{});
    defer parsed.deinit();
    const request = Request.of(parsed.value).?;
    try testing.expectEqualStrings("launch", request.command);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Args = struct { program: []const u8, stop_on_entry: bool = false };
    const args = try request.parseArguments(Args, arena.allocator());
    try testing.expectEqualStrings("a.out", args.program);

    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try encodeResponse(&out.writer, 7, request, .success, .{ .x = @as(?u8, null) });
    try testing.expectEqualStrings(
        \\{"seq":7,"type":"response","request_seq":3,"success":true,"command":"launch","body":{}}
    , out.written());
    out.clearRetainingCapacity();
    try encodeResponse(&out.writer, 8, request, .{ .failure = "no file" }, null);
    try testing.expectEqualStrings(
        \\{"seq":8,"type":"response","request_seq":3,"success":false,"command":"launch","message":"no file","body":{"error":{"id":1,"format":"no file","showUser":true}}}
    , out.written());
    out.clearRetainingCapacity();
    try encodeEvent(&out.writer, 9, "exited", .{ .exitCode = 0 });
    try testing.expectEqualStrings(
        \\{"seq":9,"type":"event","event":"exited","body":{"exitCode":0}}
    , out.written());
}
