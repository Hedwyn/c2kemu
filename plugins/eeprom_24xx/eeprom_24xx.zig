//! 24xx serial EEPROM as an I2C target plugin, and the reference example of a
//! Zig I2C target plugin: firmware storing configuration or calibration data in
//! an external EEPROM runs against it as against the real part.
//!
//! Protocol (Microchip 24xx with a 16-bit word address):
//! * write: start, two word address bytes, data bytes. Data goes to a page
//!   buffer, rolling over inside the page; the stop commits it and starts the
//!   internal write cycle (tWC), during which the device NACKs its address
//!   (ack polling). An address-only write just sets the address counter.
//! * read: returns bytes from the address counter, rolling over at the end of
//!   the memory (random read: address-only write, repeated start, read).
//!
//! Parameters:
//! * `part`: `24LC64`, `24LC256`, `24LC512` or `24AA256UID` (default);
//! * `file`: backing file, relative to the working directory; created all 0xFF
//!   (virgin part) when missing, saved at the end of the run when written to.
//!   Without it, contents are lost at exit;
//! * `write_cycle_us`: tWC, default 5000;
//! * `write_protect`: WP pin tied high: writes are ACKed but ignored, with no
//!   write cycle;
//! * 24AA256UID only: `eui48`, `eui64`, `serial` (integers), the factory values
//!   of the read-only upper eighth of the array (EUI-48 at 0x7F7A, EUI-64 at
//!   0x7FB8, 32-bit serial at 0x7FFC). They override the backing file.
//!
//! Absent and always-NACKing devices are bus faults (`fault` of the board
//! file participant), not parameters.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const c2k = @import("c2k_plugin");

const Part = struct {
    name: []const u8,
    size: u32,
    page_size: u32,
    /// Start of the read-only factory area, `size` when none.
    factory_start: u32,
};

const parts = [_]Part{
    .{ .name = "24LC64", .size = 0x2000, .page_size = 32, .factory_start = 0x2000 },
    .{ .name = "24LC256", .size = 0x8000, .page_size = 64, .factory_start = 0x8000 },
    .{ .name = "24LC512", .size = 0x10000, .page_size = 128, .factory_start = 0x10000 },
    .{ .name = "24AA256UID", .size = 0x8000, .page_size = 64, .factory_start = 0x7000 },
};

/// 24AA256UID factory values: locations and defaults.
const uid = struct {
    const eui48_address = 0x7F7A;
    const eui64_address = 0x7FB8;
    /// Manufacturer code (Microchip) and device code, before the serial.
    const codes_address = 0x7FFA;
    const codes = [2]u8{ 0x29, 0x41 };
    const serial_address = 0x7FFC;
    const default_eui48: i64 = 0x0004A3_000001;
    const default_eui64: i64 = 0x0004A3_0000000001;
    const default_serial: i64 = 0x00000001;
};

/// The emulator gives plugins no `Io`; file accesses are blocking anyway.
fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const allocator = std.heap.page_allocator;

const Eeprom = struct {
    part: *const Part,
    data: []u8,
    /// Page being written, committed by the stop.
    page: []u8,
    file: ?[]const u8,
    write_cycle_ps: u64,
    write_protect: bool,
    /// Address counter.
    pointer: u32 = 0,
    /// Word address bytes received since the last write start.
    address_bytes: u2 = 0,
    /// Data bytes received since the last write start.
    data_bytes: u32 = 0,
    /// Address of the first data byte of the write.
    write_start: u32 = 0,
    busy_until_ps: u64 = 0,
    /// Contents differ from the backing file.
    dirty: bool = false,

    fn cast(instance: *anyopaque) *Eeprom {
        return @ptrCast(@alignCast(instance));
    }

    fn pageBase(self: *const Eeprom, address: u32) u32 {
        return address & ~(self.part.page_size - 1);
    }

    /// Loads the backing file, creating it when missing. Error message on
    /// failure, naming the file, formatted into `buffer`.
    fn load(self: *Eeprom, path: []const u8, buffer: []u8) ?[:0]const u8 {
        const cwd = std.Io.Dir.cwd();
        var file = cwd.openFile(io(), path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                cwd.writeFile(io(), .{ .sub_path = path, .data = self.data }) catch |create_err|
                    return fileError(buffer, "cannot create the backing file", path, create_err);
                return null;
            },
            else => return fileError(buffer, "cannot open the backing file", path, err),
        };
        defer file.close(io());
        const length = file.length(io()) catch |err| return fileError(buffer, "cannot read the backing file", path, err);
        if (length != self.data.len) return std.mem.printSentinel(buffer, "backing file '{s}' size does not match the part ({d} bytes, {d} expected)", .{ path, length, self.data.len }, 0) catch "backing file size does not match the part";
        const count = file.readPositionalAll(io(), self.data, 0) catch |err| return fileError(buffer, "cannot read the backing file", path, err);
        if (count != self.data.len) return fileError(buffer, "cannot read the backing file", path, error.EndOfStream);
        return null;
    }

    fn fileError(buffer: []u8, what: [:0]const u8, path: []const u8, err: anyerror) [:0]const u8 {
        // Relative paths are resolved against the emulator's working directory.
        return std.mem.printSentinel(buffer, "{s} '{s}' ({t}, relative to the working directory)", .{ what, path, err }, 0) catch what;
    }

    fn save(self: *Eeprom) bool {
        const path = self.file orelse return true;
        if (!self.dirty) return true;
        std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = path, .data = self.data }) catch return false;
        self.dirty = false;
        return true;
    }

    /// Big-endian `width`-byte `value` at `address`.
    fn putFactory(self: *Eeprom, address: u32, width: u32, value: u64) void {
        for (0..width) |i| self.data[address + i] = @truncate(value >> @intCast(8 * (width - 1 - i)));
    }
};

fn create(host: *const c2k.Host, _: c2k.Role) callconv(.c) ?*anyopaque {
    var part_name: [*:0]const u8 = "24AA256UID";
    var file: ?[*:0]const u8 = null;
    var file_value: [*:0]const u8 = "";
    var write_cycle_us: i64 = 5000;
    var write_protect = false;
    var eui48 = uid.default_eui48;
    var eui64 = uid.default_eui64;
    var serial = uid.default_serial;
    if (host.param_string(host.ctx, "part", &part_name) == .invalid) return null;
    switch (host.param_string(host.ctx, "file", &file_value)) {
        .invalid => return null,
        .ok => file = file_value,
        .absent => {},
    }
    if (host.param_int(host.ctx, "write_cycle_us", &write_cycle_us) == .invalid) return null;
    if (host.param_bool(host.ctx, "write_protect", &write_protect) == .invalid) return null;
    const factory_status = [_]c2k.ParamStatus{
        host.param_int(host.ctx, "eui48", &eui48),
        host.param_int(host.ctx, "eui64", &eui64),
        host.param_int(host.ctx, "serial", &serial),
    };
    for (factory_status) |status| if (status == .invalid) return null;

    const part = for (&parts) |*part| {
        if (std.mem.eql(u8, part.name, std.mem.span(part_name))) break part;
    } else return reject(host, "unknown part (24LC64, 24LC256, 24LC512, 24AA256UID)");
    const has_uid = part.factory_start != part.size;
    if (!has_uid) for (factory_status) |status| {
        if (status == .ok) return reject(host, "eui48, eui64 and serial need a part with factory values (24AA256UID)");
    };
    if (write_cycle_us < 0) return reject(host, "write_cycle_us must not be negative");
    if (eui48 < 0 or eui48 >= 1 << 48) return reject(host, "eui48 out of range");
    if (eui64 < 0) return reject(host, "eui64 out of range");
    if (serial < 0 or serial >= 1 << 32) return reject(host, "serial out of range");

    const self = allocator.create(Eeprom) catch return null;
    const data = allocator.alloc(u8, part.size) catch {
        allocator.destroy(self);
        return null;
    };
    const page = allocator.alloc(u8, part.page_size) catch {
        allocator.free(data);
        allocator.destroy(self);
        return null;
    };
    @memset(data, 0xFF);
    self.* = .{
        .part = part,
        .data = data,
        .page = page,
        .file = if (file) |path| std.mem.span(path) else null,
        .write_cycle_ps = @as(u64, @intCast(write_cycle_us)) * 1_000_000,
        .write_protect = write_protect,
    };
    var message_buffer: [512]u8 = undefined;
    if (self.file) |path| if (self.load(path, &message_buffer)) |message| {
        destroy(self);
        return reject(host, message);
    };
    if (has_uid) {
        self.putFactory(uid.eui48_address, 6, @intCast(eui48));
        self.putFactory(uid.eui64_address, 8, @intCast(eui64));
        @memcpy(self.data[uid.codes_address..][0..2], &uid.codes);
        self.putFactory(uid.serial_address, 4, @intCast(serial));
    }
    return self;
}

fn reject(host: *const c2k.Host, message: [*:0]const u8) ?*anyopaque {
    host.reject(host.ctx, message);
    return null;
}

fn destroy(instance: *anyopaque) callconv(.c) void {
    const self = Eeprom.cast(instance);
    allocator.free(self.page);
    allocator.free(self.data);
    allocator.destroy(self);
}

fn onStart(instance: *anyopaque, now: c2k.Time, direction: c2k.I2cDirection) callconv(.c) bool {
    const self = Eeprom.cast(instance);
    if (now.ps < self.busy_until_ps) return false;
    if (direction == .write) {
        self.address_bytes = 0;
        self.data_bytes = 0;
    }
    return true;
}

fn onWrite(instance: *anyopaque, _: c2k.Time, value: u8) callconv(.c) bool {
    const self = Eeprom.cast(instance);
    if (self.address_bytes < 2) {
        self.pointer = ((self.pointer << 8) | value) & (self.part.size - 1);
        self.address_bytes += 1;
        return true;
    }
    if (self.data_bytes == 0) {
        self.write_start = self.pointer;
        @memcpy(self.page, self.data[self.pageBase(self.pointer)..][0..self.part.page_size]);
    }
    self.page[(self.write_start + self.data_bytes) & (self.part.page_size - 1)] = value;
    self.data_bytes +|= 1;
    return true;
}

fn onRead(instance: *anyopaque, _: c2k.Time, _: bool) callconv(.c) u8 {
    const self = Eeprom.cast(instance);
    defer self.pointer = (self.pointer + 1) & (self.part.size - 1);
    return self.data[self.pointer];
}

fn onStop(instance: *anyopaque, now: c2k.Time) callconv(.c) void {
    const self = Eeprom.cast(instance);
    if (self.address_bytes < 2 or self.data_bytes == 0) return;
    const base = self.pageBase(self.write_start);
    const written = @min(self.data_bytes, self.part.page_size);
    self.data_bytes = 0;
    self.pointer = base | ((self.write_start + written) & (self.part.page_size - 1));
    // Pages never straddle the factory area boundary.
    if (self.write_protect or base >= self.part.factory_start) return;
    const target = self.data[base..][0..self.part.page_size];
    if (!std.mem.eql(u8, target, self.page)) {
        @memcpy(target, self.page);
        self.dirty = true;
    }
    self.busy_until_ps = now.ps + self.write_cycle_ps;
}

fn onReset(instance: *anyopaque, kind: c2k.ResetKind) callconv(.c) void {
    if (kind != .power_on) return;
    const self = Eeprom.cast(instance);
    self.address_bytes = 0;
    self.data_bytes = 0;
    self.busy_until_ps = 0;
}

fn onPersist(instance: *anyopaque) callconv(.c) c_int {
    return if (Eeprom.cast(instance).save()) 0 else -1;
}

pub const descriptor: c2k.Plugin = .{
    .abi_version = c2k.abi_version,
    .name = "eeprom_24xx",
    .create = create,
    .destroy = destroy,
    .i2c_target = &.{
        .on_start = onStart,
        .on_write = onWrite,
        .on_read = onRead,
        .on_stop = onStop,
        .on_reset = onReset,
        .on_persist = onPersist,
    },
    .manifest = manifest.ptr,
    .manifest_len = manifest.len,
};

const manifest = @embedFile("eeprom_24xx.manifest.toml");
