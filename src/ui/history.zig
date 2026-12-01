//! Sample history of one signal for the plot panel: a bounded store of
//! (time, value) changes that can be reduced to a few points per pixel column
//! in time independent of the number of samples held.
//!
//! The stream delivers changes only, so the value of a signal between two
//! samples is the last one (steps). Samples sit in blocks of at most
//! `block_samples`; each block keeps its minimum and maximum, and one more
//! levels (per `group_samples` and per `super_samples`). A query combines whole blocks and groups, and
//! reads raw samples only at the two ends of a column, so a frame costs about
//! the number of columns whatever the depth. The oldest block is dropped when
//! the depth is exceeded. A gap (batches the emulator dropped) is stored as a
//! NaN sample and drawn as a break.
//!
//! Memory: 12 bytes per sample (u32 time offset from the block base, f64
//! value) plus about 10 % of summaries.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

pub const block_samples = 4096;
pub const group_samples = 16;
pub const super_samples = 256;
const groups_per_block = block_samples / group_samples;
const supers_per_block = block_samples / super_samples;

/// Samples a block may hold: it is closed earlier when the next sample is too far from its base for a u32 offset.
const max_offset: u64 = std.math.maxInt(u32);

const Block = struct {
    base_ps: u64,
    /// Number of the first sample of the block among all samples appended.
    start_index: usize = 0,
    offsets: std.ArrayList(u32) = .empty,
    values: std.ArrayList(f64) = .empty,
    min: f64 = std.math.inf(f64),
    max: f64 = -std.math.inf(f64),
    /// A NaN sample (gap) is in the block.
    has_gap: bool = false,
    group_min: [groups_per_block]f64 = @splat(std.math.inf(f64)),
    group_max: [groups_per_block]f64 = @splat(-std.math.inf(f64)),
    group_gap: [groups_per_block]bool = @splat(false),
    /// Time offset of the first sample of each group, to narrow a search to one group.
    group_first: [groups_per_block]u32 = @splat(0),
    super_min: [supers_per_block]f64 = @splat(std.math.inf(f64)),
    super_max: [supers_per_block]f64 = @splat(-std.math.inf(f64)),
    super_gap: [supers_per_block]bool = @splat(false),
    /// Offset of the last sample (the block's last time, without touching the sample arrays).
    last_offset: u32 = 0,

    fn deinit(self: *Block, gpa: std.mem.Allocator) void {
        self.offsets.deinit(gpa);
        self.values.deinit(gpa);
    }

    fn time(self: *const Block, index: usize) u64 {
        return self.base_ps + self.offsets.items[index];
    }

    fn lastTime(self: *const Block) u64 {
        return self.base_ps + self.last_offset;
    }
};

/// Statistics of one column of the grid, kept once the column is finished.
const ColumnStats = struct { min: f64, max: f64, last: f64, count: u32, gap: bool };

const cache_slots = 8192;

/// Direct-mapped cache of finished columns, for one column width.
const Cache = struct {
    width: u64,
    /// Column number plus one, 0 for an empty slot.
    tags: [cache_slots]u64 = undefined,
    entries: [cache_slots]ColumnStats = undefined,
};

/// Position of a sample: block ordinal (from the oldest) and index inside it.
const Position = struct { block: usize, index: usize };

pub const Range = struct {
    min: f64 = std.math.inf(f64),
    max: f64 = -std.math.inf(f64),
    gap: bool = false,
    count: usize = 0,

    fn add(self: *Range, value: f64) void {
        self.count += 1;
        if (std.math.isNan(value)) {
            self.gap = true;
            return;
        }
        self.min = @min(self.min, value);
        self.max = @max(self.max, value);
    }

    fn merge(self: *Range, min: f64, max: f64, gap: bool, count: usize) void {
        self.count += count;
        self.gap = self.gap or gap;
        self.min = @min(self.min, min);
        self.max = @max(self.max, max);
    }
};

/// Linear mapping applied to values when points are produced (view rule scale and offset).
pub const Mapping = struct {
    scale: f64 = 1,
    offset: f64 = 0,
    /// Added after the mapping: vertical position of a digital lane.
    lane: f64 = 0,

    fn apply(self: Mapping, value: f64) f64 {
        return value * self.scale + self.offset + self.lane;
    }
};

pub const Shape = enum {
    /// Straight lines between samples (a measured quantity).
    analog,
    /// Steps between 0 and 1.
    digital,
};

/// Points of one trace, reused from frame to frame.
pub const Points = struct {
    xs: std.ArrayList(f64) = .empty,
    ys: std.ArrayList(f64) = .empty,

    pub fn deinit(self: *Points, gpa: std.mem.Allocator) void {
        self.xs.deinit(gpa);
        self.ys.deinit(gpa);
    }

    pub fn clear(self: *Points) void {
        self.xs.clearRetainingCapacity();
        self.ys.clearRetainingCapacity();
    }

    pub fn len(self: *const Points) usize {
        return self.xs.items.len;
    }

    fn push(self: *Points, gpa: std.mem.Allocator, x: f64, y: f64) !void {
        try self.xs.append(gpa, x);
        try self.ys.append(gpa, y);
    }
};

pub const History = struct {
    gpa: std.mem.Allocator,
    blocks: std.ArrayList(Block) = .empty,
    /// Blocks before this one were dropped; `blocks.items[first_block..]` are live.
    first_block: usize = 0,
    count: usize = 0,
    /// Samples kept at most (whole blocks are dropped, so up to one block less).
    depth: usize,
    /// Samples appended since the start, dropped ones included.
    total: usize = 0,
    cache: ?*Cache = null,

    pub fn init(gpa: std.mem.Allocator, depth: usize) History {
        return .{ .gpa = gpa, .depth = @max(depth, block_samples) };
    }

    pub fn deinit(self: *History) void {
        for (self.live()) |*block| block.deinit(self.gpa);
        self.blocks.deinit(self.gpa);
        if (self.cache) |cache| self.gpa.destroy(cache);
    }

    fn live(self: *History) []Block {
        return self.blocks.items[self.first_block..];
    }

    fn liveConst(self: *const History) []const Block {
        return self.blocks.items[self.first_block..];
    }

    pub fn isEmpty(self: *const History) bool {
        return self.count == 0;
    }

    /// Time of the oldest and of the newest sample.
    pub fn firstTime(self: *const History) ?u64 {
        const blocks = self.liveConst();
        return if (blocks.len == 0) null else blocks[0].base_ps;
    }

    pub fn lastTime(self: *const History) ?u64 {
        const blocks = self.liveConst();
        return if (blocks.len == 0) null else blocks[blocks.len - 1].lastTime();
    }

    pub fn bytes(self: *const History) usize {
        var total: usize = 0;
        for (self.liveConst()) |block| total += block.offsets.capacity * 4 + block.values.capacity * 8 + @sizeOf(Block);
        return total;
    }

    /// Appends a sample; times never go back (the stream guarantees it), an older one is taken as the last time.
    pub fn append(self: *History, time_ps: u64, value: f64) !void {
        const last = self.lastTime() orelse 0;
        const time = @max(time_ps, last);
        var block = self.openBlock(time);
        if (block == null) {
            try self.blocks.append(self.gpa, .{ .base_ps = time, .start_index = self.total });
            block = &self.blocks.items[self.blocks.items.len - 1];
        }
        const target = block.?;
        const index = target.offsets.items.len;
        const offset: u32 = @intCast(time - target.base_ps);
        try target.offsets.append(self.gpa, offset);
        errdefer _ = target.offsets.pop();
        try target.values.append(self.gpa, value);
        const group = index / group_samples;
        if (index % group_samples == 0) target.group_first[group] = offset;
        target.last_offset = offset;
        if (std.math.isNan(value)) {
            target.has_gap = true;
            target.group_gap[group] = true;
            target.super_gap[index / super_samples] = true;
        } else {
            target.min = @min(target.min, value);
            target.max = @max(target.max, value);
            target.group_min[group] = @min(target.group_min[group], value);
            target.group_max[group] = @max(target.group_max[group], value);
            const super = index / super_samples;
            target.super_min[super] = @min(target.super_min[super], value);
            target.super_max[super] = @max(target.super_max[super], value);
        }
        self.count += 1;
        self.total += 1;
        while (self.count > self.depth and self.liveCount() > 1) self.dropOldest();
    }

    /// Marks a break in the data at `time_ps`.
    pub fn appendGap(self: *History, time_ps: u64) !void {
        if (self.count == 0) return;
        try self.append(time_ps, std.math.nan(f64));
    }

    fn liveCount(self: *const History) usize {
        return self.blocks.items.len - self.first_block;
    }

    /// The last block when it can take a sample at `time`.
    fn openBlock(self: *History, time: u64) ?*Block {
        const blocks = self.live();
        if (blocks.len == 0) return null;
        const block = &blocks[blocks.len - 1];
        if (block.offsets.items.len >= block_samples or time - block.base_ps > max_offset) return null;
        return block;
    }

    fn dropOldest(self: *History) void {
        const block = &self.blocks.items[self.first_block];
        self.count -= block.offsets.items.len;
        block.deinit(self.gpa);
        self.first_block += 1;
        // Compact now and then: the dropped entries are inert but take room.
        if (self.first_block >= 256) {
            std.mem.copyForwards(Block, self.blocks.items[0 .. self.blocks.items.len - self.first_block], self.blocks.items[self.first_block..]);
            self.blocks.items.len -= self.first_block;
            self.first_block = 0;
        }
    }

    // Search.

    /// First position at or after `from` whose time is at least `time_ps`, or the end. Callers sweep forward,
    /// so the block is found by galloping from `from` and the sample through the group table.
    fn lowerBound(self: *const History, time_ps: u64, from: Position) Position {
        const blocks = self.liveConst();
        var lo = from.block;
        var step: usize = 1;
        var hi = lo;
        // Gallop to a block whose last sample reaches the time.
        while (hi < blocks.len and blocks[hi].lastTime() < time_ps) {
            lo = hi + 1;
            hi += step;
            step *= 2;
        }
        hi = @min(hi + 1, blocks.len);
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (blocks[mid].lastTime() < time_ps) lo = mid + 1 else hi = mid;
        }
        if (lo >= blocks.len) return .{ .block = blocks.len, .index = 0 };
        const block = &blocks[lo];
        const len = block.offsets.items.len;
        const floor_index: usize = if (lo == from.block) from.index else 0;
        // Last group that starts before the time, then the sample inside it.
        const groups = (len + group_samples - 1) / group_samples;
        const target = time_ps -| block.base_ps;
        var group_lo = floor_index / group_samples;
        var group_hi = groups;
        while (group_lo + 1 < group_hi) {
            const mid = group_lo + (group_hi - group_lo) / 2;
            if (block.group_first[mid] < target) group_lo = mid else group_hi = mid;
        }
        var low = @max(group_lo * group_samples, floor_index);
        var high = @min((group_lo + 1) * group_samples, len);
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (block.time(mid) < time_ps) low = mid + 1 else high = mid;
        }
        return .{ .block = lo, .index = low };
    }

    /// Number of the sample at `position` among all samples appended (the end position gives the total).
    fn globalIndex(self: *const History, position: Position) usize {
        const blocks = self.liveConst();
        if (position.block >= blocks.len) return self.total;
        return blocks[position.block].start_index + position.index;
    }

    fn valueOfPosition(self: *const History, position: Position) f64 {
        return self.liveConst()[position.block].values.items[position.index];
    }

    fn timeOfPosition(self: *const History, position: Position) u64 {
        return self.liveConst()[position.block].time(position.index);
    }

    /// Sample before `position`, if any.
    fn previous(self: *const History, position: Position) ?Position {
        if (position.index > 0) return .{ .block = position.block, .index = position.index - 1 };
        if (position.block == 0) return null;
        const last = self.liveConst()[position.block - 1].offsets.items.len - 1;
        return .{ .block = position.block - 1, .index = last };
    }

    /// Statistics of the samples from `start` up to `end` (exclusive): whole blocks and groups from their
    /// summaries, raw samples at the ends.
    fn statistics(self: *const History, start: Position, end: Position) Range {
        var range: Range = .{};
        const blocks = self.liveConst();
        var position = start;
        while (position.block < end.block or (position.block == end.block and position.index < end.index)) {
            const block = &blocks[position.block];
            const limit = if (position.block == end.block) end.index else block.offsets.items.len;
            if (position.index == 0 and limit == block.offsets.items.len) {
                range.merge(block.min, block.max, block.has_gap, limit);
                position = .{ .block = position.block + 1, .index = 0 };
                continue;
            }
            // Raw up to a group boundary, groups, raw tail.
            var index = position.index;
            while (index < limit) {
                const group = index / group_samples;
                if (index % super_samples == 0 and index + super_samples <= limit) {
                    const super = index / super_samples;
                    range.merge(block.super_min[super], block.super_max[super], block.super_gap[super], super_samples);
                    index += super_samples;
                } else if (index % group_samples == 0 and index + group_samples <= limit) {
                    range.merge(block.group_min[group], block.group_max[group], block.group_gap[group], group_samples);
                    index += group_samples;
                } else {
                    range.add(block.values.items[index]);
                    index += 1;
                }
            }
            position = .{ .block = position.block + 1, .index = 0 };
        }
        return range;
    }

    // Queries.

    /// Value held at `time_ps` (the last sample at or before it); null before the first sample or in a gap.
    pub fn valueAt(self: *const History, time_ps: u64) ?f64 {
        const found = self.lowerBound(time_ps +| 1, .{ .block = 0, .index = 0 });
        const before = self.previous(found) orelse return null;
        const value = self.valueOfPosition(before);
        return if (std.math.isNan(value)) null else value;
    }

    /// Time of the stored sample nearest to `time_ps`, exact in picoseconds.
    pub fn nearestSample(self: *const History, time_ps: u64) ?u64 {
        if (self.count == 0) return null;
        const after = self.lowerBound(time_ps, .{ .block = 0, .index = 0 });
        const before = self.previous(after);
        const end = self.liveConst().len;
        if (after.block == end) return self.timeOfPosition(before.?);
        const t_after = self.timeOfPosition(after);
        const b = before orelse return t_after;
        const t_before = self.timeOfPosition(b);
        return if (time_ps - t_before <= t_after - time_ps) t_before else t_after;
    }

    /// Time of the nearest sample at which the value changed (an edge), looking at both sides of `time_ps`.
    /// Samples that repeat the previous value (boundary watches) are not edges.
    pub fn nearestEdge(self: *const History, time_ps: u64) ?u64 {
        const nearest = self.nearestSample(time_ps) orelse return null;
        // Walk to the closest sample that differs from its predecessor, in both directions, bounded.
        const found = self.lowerBound(nearest, .{ .block = 0, .index = 0 });
        var forward: ?u64 = null;
        var backward: ?u64 = null;
        var position = found;
        var steps: usize = 0;
        const end = self.liveConst().len;
        while (position.block < end and steps < 4 * block_samples) : (steps += 1) {
            if (self.isEdge(position)) {
                forward = self.timeOfPosition(position);
                break;
            }
            position = self.next(position);
        }
        position = found;
        steps = 0;
        while (steps < 4 * block_samples) : (steps += 1) {
            if (self.isEdge(position)) {
                backward = self.timeOfPosition(position);
                break;
            }
            position = self.previous(position) orelse break;
        }
        if (forward == null) return backward;
        if (backward == null) return forward;
        const distance_forward = forward.? -| time_ps;
        const distance_backward = time_ps -| backward.?;
        return if (distance_backward <= distance_forward) backward else forward;
    }

    fn next(self: *const History, position: Position) Position {
        const block = &self.liveConst()[position.block];
        if (position.index + 1 < block.offsets.items.len) return .{ .block = position.block, .index = position.index + 1 };
        return .{ .block = position.block + 1, .index = 0 };
    }

    fn isEdge(self: *const History, position: Position) bool {
        const before = self.previous(position) orelse return true;
        const now = self.valueOfPosition(position);
        const was = self.valueOfPosition(before);
        return std.math.isNan(now) or std.math.isNan(was) or now != was;
    }

    /// Points for the window [`t0`, `t1`] (ps) shown over about `columns` pixel columns. At most about two
    /// points per column for analog traces and three for digital ones, whatever the number of samples; a window
    /// that holds fewer samples than that is drawn exactly.
    ///
    /// Columns sit on a fixed time grid (their width is quantized, in steps of 9 %), so the statistics of a
    /// finished column are kept and reused by the next frames: panning, or new data on the right, only
    /// computes the columns that are new.
    pub fn decimate(
        self: *History,
        gpa: std.mem.Allocator,
        t0: f64,
        t1: f64,
        columns: usize,
        shape: Shape,
        mapping: Mapping,
        out: *Points,
    ) !void {
        out.clear();
        if (self.count == 0 or columns == 0 or !(t1 > t0)) return;
        const first_time = self.firstTime().?;
        const last_time = self.lastTime().?;
        const lo_ps: u64 = if (t0 <= 0) 0 else @intFromFloat(@min(t0, 1.8e19));
        const hi_ps: u64 = if (t1 <= 0) 0 else @intFromFloat(@min(t1, 1.8e19));
        if (hi_ps < first_time) return;
        const origin: Position = .{ .block = 0, .index = 0 };
        // Samples of the window, with the one before it (its value is held into the window).
        const window_start = self.lowerBound(lo_ps, origin);
        const window_end = self.lowerBound(hi_ps +| 1, window_start);
        const held = self.previous(window_start);
        const in_window = self.globalIndex(window_end) - self.globalIndex(window_start);
        const held_value: ?f64 = if (held) |position| self.valueOfPosition(position) else null;

        if (in_window <= 2 * columns) {
            try self.exactPoints(gpa, shape, mapping, window_start, window_end, held_value, t0, t1, last_time, out);
            return;
        }
        try self.columnPoints(gpa, shape, mapping, t0, t1, columns, last_time, out);
    }

    fn exactPoints(
        self: *const History,
        gpa: std.mem.Allocator,
        shape: Shape,
        mapping: Mapping,
        start: Position,
        stop: Position,
        held_value: ?f64,
        t0: f64,
        t1: f64,
        last_time: u64,
        out: *Points,
    ) !void {
        var level: ?f64 = held_value;
        if (level) |value| if (!std.math.isNan(value)) try out.push(gpa, t0, mapping.apply(value));
        var position = start;
        while (position.block < stop.block or (position.block == stop.block and position.index < stop.index)) : (position = self.next(position)) {
            const time: f64 = @floatFromInt(self.timeOfPosition(position));
            const value = self.valueOfPosition(position);
            if (std.math.isNan(value)) {
                try out.push(gpa, time, std.math.nan(f64));
                level = null;
                continue;
            }
            if (shape == .digital) if (level) |previous_level| try out.push(gpa, time, mapping.apply(previous_level));
            try out.push(gpa, time, mapping.apply(value));
            level = value;
        }
        // Held to the end of the window, but not past the data: the last sample is the last known value.
        if (level) |value| {
            const reach = @min(t1, @as(f64, @floatFromInt(last_time)));
            if (shape == .digital or out.len() == 0 or reach > out.xs.items[out.len() - 1]) try out.push(gpa, @max(reach, t0), mapping.apply(value));
        }
    }

    /// Forgets the kept columns (measurements of a cold start).
    pub fn dropCache(self: *History) void {
        if (self.cache) |cache| self.gpa.destroy(cache);
        self.cache = null;
    }

    /// Width of a column in ps: the ideal width rounded down on a grid of 8 steps per octave, so that it stays
    /// the same while the window is panned and moves little while it is zoomed.
    fn quantizeWidth(ideal: f64) u64 {
        if (!(ideal > 1)) return 1;
        const steps = @floor(std.math.log2(ideal) * 8);
        return @max(1, @as(u64, @intFromFloat(@floor(std.math.pow(f64, 2, steps / 8)))));
    }

    /// Statistics of column `column` of the grid, from the cache when finished before.
    fn columnStatistics(self: *History, cache: *Cache, column: u64, width: u64, last_time: u64, from: *Position) !ColumnStats {
        const slot = column % cache_slots;
        if (cache.tags[slot] == column + 1) return cache.entries[slot];
        const column_start = column * width;
        const column_end = column_start +| width;
        const first = self.lowerBound(column_start, from.*);
        const after = self.lowerBound(column_end, first);
        from.* = after;
        const range = self.statistics(first, after);
        var entry: ColumnStats = .{ .min = range.min, .max = range.max, .gap = range.gap, .count = @intCast(range.count), .last = 0 };
        if (range.count > 0) entry.last = self.valueOfPosition(self.previous(after).?);
        // Finished: nothing can be appended inside it any more.
        if (last_time >= column_end) {
            cache.tags[slot] = column + 1;
            cache.entries[slot] = entry;
        }
        return entry;
    }

    fn columnPoints(
        self: *History,
        gpa: std.mem.Allocator,
        shape: Shape,
        mapping: Mapping,
        t0: f64,
        t1: f64,
        columns: usize,
        last_time: u64,
        out: *Points,
    ) !void {
        const width = quantizeWidth((t1 - t0) / @as(f64, @floatFromInt(columns)));
        const cache = try self.columnCache(width);
        const width_f: f64 = @floatFromInt(width);
        const first_column: u64 = @intFromFloat(@floor(@max(t0, 0) / width_f));
        const last_column: u64 = @intFromFloat(@floor(@max(t1, 0) / width_f));
        // Value held into the first column.
        var from: Position = .{ .block = 0, .index = 0 };
        var level: ?f64 = null;
        if (self.previous(self.lowerBound(first_column * width, from))) |position| {
            const value = self.valueOfPosition(position);
            if (!std.math.isNan(value)) level = value;
        }
        // Last level emitted (digital), to skip columns that change nothing.
        var emitted: ?f64 = null;
        var last_y: f64 = 0;
        var column = first_column;
        while (column <= last_column) : (column += 1) {
            const range = try self.columnStatistics(cache, column, width, last_time, &from);
            // No sample: the line already joins the neighbouring columns.
            if (range.count == 0) continue;
            const xa = @as(f64, @floatFromInt(column)) * width_f;
            const xb = xa + width_f;
            switch (shape) {
                .analog => {
                    if (range.gap) try out.push(gpa, xa, std.math.nan(f64));
                    if (range.min <= range.max) {
                        const mid = (xa + xb) / 2;
                        var y_min = mapping.apply(range.min);
                        var y_max = mapping.apply(range.max);
                        if (mapping.scale < 0) std.mem.swap(f64, &y_min, &y_max);
                        // Order the pair so the line travels the shortest way from the previous point.
                        if (@abs(last_y - y_min) <= @abs(last_y - y_max)) {
                            try out.push(gpa, mid, y_min);
                            try out.push(gpa, mid, y_max);
                            last_y = y_max;
                        } else {
                            try out.push(gpa, mid, y_max);
                            try out.push(gpa, mid, y_min);
                            last_y = y_min;
                        }
                    }
                },
                .digital => {
                    if (range.gap) {
                        try out.push(gpa, xa, std.math.nan(f64));
                        emitted = null;
                    }
                    const entry_level = level orelse (if (range.min <= range.max) range.min else 0);
                    if (range.min <= range.max and (range.min != range.max or range.min != entry_level)) {
                        // Mixed column (or a change): start level, then the other one across the column, then
                        // the level the column ends on: the line must not slope towards the next point.
                        const other = if (range.min == range.max) range.min else if (entry_level == range.min) range.max else range.min;
                        try out.push(gpa, xa, mapping.apply(entry_level));
                        try out.push(gpa, xa, mapping.apply(other));
                        try out.push(gpa, xb, mapping.apply(other));
                        emitted = other;
                        if (!std.math.isNan(range.last) and range.last != other) {
                            try out.push(gpa, xb, mapping.apply(range.last));
                            emitted = range.last;
                        }
                    } else if (emitted == null or emitted.? != entry_level) {
                        try out.push(gpa, xa, mapping.apply(entry_level));
                        emitted = entry_level;
                    }
                },
            }
            level = if (std.math.isNan(range.last)) null else range.last;
        }
        // Reach the end of the data (or window) with the last value.
        if (level) |value| {
            const reach = @min(t1, @as(f64, @floatFromInt(last_time)));
            if (shape == .digital) {
                try out.push(gpa, reach, mapping.apply(value));
            } else if (out.len() == 0 or reach > out.xs.items[out.len() - 1]) {
                try out.push(gpa, reach, mapping.apply(value));
            }
        }
    }

    /// The column cache for columns `width` ps wide, emptied when the width changed.
    fn columnCache(self: *History, width: u64) !*Cache {
        const cache = self.cache orelse blk: {
            const created = try self.gpa.create(Cache);
            created.* = .{ .width = width };
            @memset(&created.tags, 0);
            self.cache = created;
            break :blk created;
        };
        if (cache.width != width) {
            cache.width = width;
            @memset(&cache.tags, 0);
        }
        return cache;
    }
};

// Tests.

const testing = std.testing;

fn fill(history: *History, count: usize, period_ps: u64) !void {
    var i: usize = 0;
    while (i < count) : (i += 1) try history.append(i * period_ps, @floatFromInt(i % 1000));
}

test "append across blocks and valueAt" {
    var history: History = .init(testing.allocator, 1 << 20);
    defer history.deinit();
    try fill(&history, 3 * block_samples + 17, 10);
    try testing.expectEqual(@as(usize, 3 * block_samples + 17), history.count);
    try testing.expectEqual(@as(?u64, 0), history.firstTime());
    try testing.expectEqual(@as(?f64, 5), history.valueAt(55));
    try testing.expectEqual(@as(?f64, 5), history.valueAt(50));
    try testing.expectEqual(@as(?f64, 4), history.valueAt(49));
    try testing.expectEqual(@as(?u64, 40), history.nearestSample(43));
    try testing.expectEqual(@as(?u64, 50), history.nearestSample(46));
}

test "valueAt before the first sample is null" {
    var history: History = .init(testing.allocator, 1 << 20);
    defer history.deinit();
    try history.append(100, 1);
    try testing.expectEqual(@as(?f64, null), history.valueAt(99));
    try testing.expectEqual(@as(?f64, 1), history.valueAt(100));
}

test "ring drops the oldest blocks" {
    var history: History = .init(testing.allocator, 2 * block_samples);
    defer history.deinit();
    try fill(&history, 10 * block_samples, 10);
    try testing.expect(history.count <= 2 * block_samples + block_samples);
    try testing.expect(history.count >= 2 * block_samples);
    const first = history.firstTime().?;
    try testing.expect(first > 0);
    try testing.expectEqual(@as(?u64, 10 * block_samples * 10 - 10), history.lastTime());
    try testing.expectEqual(@as(?f64, null), history.valueAt(first - 1));
}

test "a block closes when the time offset would overflow" {
    var history: History = .init(testing.allocator, 1 << 20);
    defer history.deinit();
    try history.append(0, 1);
    try history.append(10_000_000_000, 2); // 10 ms: beyond a u32 of ps
    try history.append(10_000_000_005, 3);
    try testing.expectEqual(@as(usize, 2), history.liveCount());
    try testing.expectEqual(@as(?u64, 10_000_000_000), history.nearestSample(10_000_000_001));
    try testing.expectEqual(@as(?f64, 2), history.valueAt(10_000_000_004));
}

fn bruteMinMax(history: *History, a: u64, b: u64) struct { min: f64, max: f64 } {
    var min = std.math.inf(f64);
    var max = -std.math.inf(f64);
    for (history.liveConst()) |block| {
        for (block.offsets.items, block.values.items) |offset, value| {
            const time = block.base_ps + offset;
            if (time >= a and time < b) {
                min = @min(min, value);
                max = @max(max, value);
            }
        }
    }
    return .{ .min = min, .max = max };
}

test "statistics equal a brute-force scan" {
    var history: History = .init(testing.allocator, 1 << 22);
    defer history.deinit();
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    var time: u64 = 0;
    var i: usize = 0;
    while (i < 20 * block_samples + 123) : (i += 1) {
        time += 1 + random.uintLessThan(u64, 50);
        try history.append(time, random.float(f64) * 200 - 100);
    }
    var trial: usize = 0;
    while (trial < 300) : (trial += 1) {
        const a = random.uintLessThan(u64, time);
        const b = a + random.uintLessThan(u64, time - a + 1);
        const start = history.lowerBound(a, .{ .block = 0, .index = 0 });
        const stop = history.lowerBound(b, start);
        const range = history.statistics(start, stop);
        const expected = bruteMinMax(&history, a, b);
        try testing.expectEqual(expected.min, range.min);
        try testing.expectEqual(expected.max, range.max);
    }
}

test "a pulse narrower than a pixel stays visible" {
    // 1 s window over 1000 columns, a 20 ns pulse in the middle of a signal that toggles slowly elsewhere.
    var history: History = .init(testing.allocator, 1 << 20);
    defer history.deinit();
    try history.append(0, 0);
    // Dense toggling elsewhere so that the window is decimated (more samples than 2 per column).
    var t: u64 = 1_000_000; // 1 us
    var i: usize = 0;
    while (i < 6000) : (i += 1) {
        try history.append(t, @floatFromInt(i % 2));
        t += 1_000_000;
    }
    // Quiet low level then the pulse at 0.5 s, 20 ns wide.
    try history.append(499_990_000_000, 0);
    try history.append(500_000_000_000, 1);
    try history.append(500_020_000_000, 0);
    try history.append(900_000_000_000, 0);
    var points: Points = .{};
    defer points.deinit(testing.allocator);
    try history.decimate(testing.allocator, 0, 1e12, 1000, .digital, .{}, &points);
    try testing.expect(points.len() <= 3 * 1000 + 2);
    var seen_high = false;
    for (points.xs.items, points.ys.items) |x, y| {
        if (x >= 4.99e11 and x <= 5.02e11 and y == 1) seen_high = true;
    }
    try testing.expect(seen_high);
    // The pulse is a pulse: after it the line is back at 0 within a column, never a ramp across the quiet stretch.
    for (points.xs.items[1..], points.ys.items[1..], 0..) |x, y, k| {
        if (y != points.ys.items[k]) try testing.expect(x - points.xs.items[k] <= 2e9);
    }
    try testing.expectEqual(@as(f64, 0), points.ys.items[points.len() - 1]);
}

test "decimation stays within twice the columns for analog traces" {
    var history: History = .init(testing.allocator, 1 << 22);
    defer history.deinit();
    try fill(&history, 200_000, 1000);
    var points: Points = .{};
    defer points.deinit(testing.allocator);
    try history.decimate(testing.allocator, 0, 200_000 * 1000, 500, .analog, .{}, &points);
    // Columns are on a grid whose width is rounded down by up to 9 %.
    try testing.expect(points.len() <= 2 * 500 * 11 / 10 + 4);
    // Extremes of the signal are in the output.
    var max: f64 = -1;
    var min: f64 = 1e9;
    for (points.ys.items) |y| {
        max = @max(max, y);
        min = @min(min, y);
    }
    try testing.expectEqual(@as(f64, 999), max);
    try testing.expectEqual(@as(f64, 0), min);
}

test "cached columns give the points of a fresh computation while data arrives and the window pans" {
    var live: History = .init(testing.allocator, 1 << 22);
    defer live.deinit();
    var prng = std.Random.DefaultPrng.init(3);
    const random = prng.random();
    var time: u64 = 0;
    var live_points: Points = .{};
    defer live_points.deinit(testing.allocator);
    var fresh_points: Points = .{};
    defer fresh_points.deinit(testing.allocator);
    var round: usize = 0;
    while (round < 12) : (round += 1) {
        var i: usize = 0;
        while (i < 30_000) : (i += 1) {
            time += 1 + random.uintLessThan(u64, 40);
            try live.append(time, @floatFromInt(random.uintLessThan(u32, 100)));
        }
        const window = @as(f64, @floatFromInt(time)) / 2;
        const t0 = @as(f64, @floatFromInt(time)) - window - @as(f64, @floatFromInt(round)) * 1000;
        const t1 = t0 + window;
        // A history with the same samples and no cache.
        var fresh: History = .init(testing.allocator, 1 << 22);
        defer fresh.deinit();
        for (live.liveConst()) |block| {
            for (block.offsets.items, block.values.items) |offset, value| try fresh.append(block.base_ps + offset, value);
        }
        try live.decimate(testing.allocator, t0, t1, 400, .analog, .{}, &live_points);
        try fresh.decimate(testing.allocator, t0, t1, 400, .analog, .{}, &fresh_points);
        try testing.expectEqualSlices(f64, fresh_points.xs.items, live_points.xs.items);
        try testing.expectEqualSlices(f64, fresh_points.ys.items, live_points.ys.items);
    }
}

test "few samples are drawn exactly, digital with steps" {
    var history: History = .init(testing.allocator, 1 << 20);
    defer history.deinit();
    try history.append(0, 0);
    try history.append(100, 1);
    try history.append(300, 0);
    var points: Points = .{};
    defer points.deinit(testing.allocator);
    try history.decimate(testing.allocator, 0, 400, 100, .digital, .{}, &points);
    // Steps: (0,0) held to (100,0), up (100,1), to (300,1), down (300,0), held to the last sample.
    var found_vertical = false;
    for (points.xs.items[1..], points.ys.items[1..], 0..) |x, y, k| {
        if (x == points.xs.items[k] and y != points.ys.items[k]) found_vertical = true;
    }
    try testing.expect(found_vertical);
    try testing.expectEqual(@as(f64, 100), points.xs.items[1]);
}

test "gap breaks the line" {
    var history: History = .init(testing.allocator, 1 << 20);
    defer history.deinit();
    try history.append(0, 1);
    try history.append(100, 2);
    try history.appendGap(150);
    try history.append(400, 3);
    var points: Points = .{};
    defer points.deinit(testing.allocator);
    try history.decimate(testing.allocator, 0, 500, 100, .analog, .{}, &points);
    var nan_seen = false;
    for (points.ys.items) |y| {
        if (std.math.isNan(y)) nan_seen = true;
    }
    try testing.expect(nan_seen);
    try testing.expectEqual(@as(?f64, null), history.valueAt(200));
}

test "mapping scales and offsets" {
    var history: History = .init(testing.allocator, 1 << 20);
    defer history.deinit();
    try history.append(0, 10);
    try history.append(10, 20);
    var points: Points = .{};
    defer points.deinit(testing.allocator);
    try history.decimate(testing.allocator, 0, 20, 100, .analog, .{ .scale = 0.5, .offset = 1 }, &points);
    try testing.expectEqual(@as(f64, 6), points.ys.items[0]);
    try testing.expectEqual(@as(f64, 11), points.ys.items[1]);
}

test "nearest edge skips repeated values" {
    var history: History = .init(testing.allocator, 1 << 20);
    defer history.deinit();
    try history.append(0, 0);
    try history.append(100, 0); // boundary sample, same value
    try history.append(200, 1);
    try history.append(300, 1);
    try testing.expectEqual(@as(?u64, 200), history.nearestEdge(120));
    try testing.expectEqual(@as(?u64, 200), history.nearestEdge(290));
}

