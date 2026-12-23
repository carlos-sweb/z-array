const std = @import("std");
const ZArrayError = @import("../errors.zig").ZArrayError;

/// Basic array methods (push, pop, shift, unshift, etc.)
pub fn BasicMethods(comptime T: type) type {
    return struct {
        const Self = @import("../zarray.zig").ZArray(T);

        /// ECMAScript push() - Add one or more elements to the end
        /// Returns the new length of the array
        pub fn push(self: *Self, value: T) !usize {
            if (self.holey == null) {
                try self.items.append(self.allocator, value);
                return self.items.items.len;
            }
            const idx = self.length();
            try self.set(idx, value);
            return self.length();
        }

        /// Push multiple values at once
        pub fn pushMany(self: *Self, values: []const T) !usize {
            if (self.holey == null) {
                try self.items.appendSlice(self.allocator, values);
                return self.items.items.len;
            }
            for (values) |v| _ = try self.push(v);
            return self.length();
        }

        /// ECMAScript pop() - Remove and return the last element
        pub fn pop(self: *Self) ?T {
            if (self.holey == null) {
                if (self.items.items.len == 0) return null;
                return self.items.pop();
            }
            const h = self.holey.?;
            const len = self.length();
            if (len == 0) return null;
            const last_idx = len - 1;
            var result: ?T = null;
            if (h.sparse) |*sp| {
                if (last_idx <= std.math.maxInt(u32)) {
                    if (sp.fetchRemove(@intCast(last_idx))) |kv| {
                        result = kv.value;
                    }
                }
            }
            if (last_idx < self.items.items.len) {
                const was_hole = self.isHoleBitSet(last_idx);
                self.clearHoleBit(last_idx);
                if (last_idx == self.items.items.len - 1) {
                    const v = self.items.pop();
                    if (result == null and !was_hole) {
                        result = v;
                    }
                } else if (result == null and !was_hole) {
                    result = self.items.items[last_idx];
                }
                self.trimHoleMask();
            }
            h.logical_length = @intCast(last_idx);
            return result;
        }

        /// ECMAScript shift() - Remove and return the first element
        pub fn shift(self: *Self) ?T {
            if (self.holey == null) {
                if (self.items.items.len == 0) return null;
                return self.items.orderedRemove(0);
            }
            const h = self.holey.?;
            const len = self.length();
            if (len == 0) return null;
            var result: ?T = null;
            const old_dense_len = self.items.items.len;
            if (old_dense_len > 0) {
                const was_hole = self.isHoleBitSet(0);
                const v = self.items.orderedRemove(0);
                if (!was_hole) result = v;
                self.shiftHoleMaskLeft(old_dense_len, 0, 1);
            }
            if (h.sparse) |*sp| {
                if (sp.fetchRemove(0)) |kv| {
                    if (result == null) result = kv.value;
                }
                self.reindexSparseForSplice(0, 1, 0) catch {};
            }
            h.logical_length = @intCast(len - 1);
            return result;
        }

        /// ECMAScript unshift() - Add one or more elements to the beginning
        /// Returns the new length
        pub fn unshift(self: *Self, value: T) !usize {
            if (self.holey == null) {
                try self.items.insert(self.allocator, 0, value);
                return self.items.items.len;
            }
            return self.unshiftMany(&[_]T{value});
        }

        /// Unshift multiple values at once
        pub fn unshiftMany(self: *Self, values: []const T) !usize {
            if (self.holey == null) {
                try self.items.insertSlice(self.allocator, 0, values);
                return self.items.items.len;
            }
            if (values.len == 0) return self.length();
            if (!self.isLengthWritable()) return ZArrayError.LengthNotWritable;

            const h = self.holey.?;
            const cur_len = self.length();
            const count = values.len;
            const new_len = cur_len + count;
            if (new_len > std.math.maxInt(u32)) return ZArrayError.IndexOutOfBounds;

            const old_dense_len = self.items.items.len;
            if (h.hole_mask.items.len > 0) {
                try self.ensureHoleMaskCapacity(old_dense_len + count);
            }
            try self.items.ensureTotalCapacity(self.allocator, old_dense_len + count);
            try self.reindexSparseForSplice(0, 0, count);
            try self.items.insertSlice(self.allocator, 0, values);
            try self.shiftHoleMaskRange(old_dense_len, 0, 0, count);
            h.logical_length = @intCast(new_len);
            return new_len;
        }

        /// ECMAScript fill() - Fill array with a value. Negative start/end count from
        /// the end, matching at()/slice()/splice()/copyWithin()/with().
        pub fn fill(self: *Self, value: T, start_opt: ?isize, end_opt: ?isize) void {
            if (self.holey == null) {
                const len: isize = @intCast(self.items.items.len);
                if (len == 0) return;

                const norm_start = normalize: {
                    const s = start_opt orelse 0;
                    const s_norm = if (s < 0) @max(len + s, 0) else @min(s, len);
                    break :normalize @as(usize, @intCast(s_norm));
                };

                const norm_end = normalize: {
                    const e = end_opt orelse len;
                    const e_norm = if (e < 0) @max(len + e, 0) else @min(e, len);
                    break :normalize @as(usize, @intCast(e_norm));
                };

                if (norm_start >= norm_end) return;

                var i = norm_start;
                while (i < norm_end) : (i += 1) {
                    self.items.items[i] = value;
                }
                return;
            }

            const len_usize = self.length();
            if (len_usize == 0) return;
            const len: isize = @intCast(len_usize);

            const norm_start = normalize: {
                const s = start_opt orelse 0;
                const s_norm = if (s < 0) @max(len + s, 0) else @min(s, len);
                break :normalize @as(usize, @intCast(s_norm));
            };

            const norm_end = normalize: {
                const e = end_opt orelse len;
                const e_norm = if (e < 0) @max(len + e, 0) else @min(e, len);
                break :normalize @as(usize, @intCast(e_norm));
            };

            if (norm_start >= norm_end) return;

            var i = norm_start;
            while (i < norm_end) : (i += 1) {
                self.set(i, value) catch return;
            }
        }

        /// ECMAScript copyWithin() - Shallow copy part of array to another location
        pub fn copyWithin(self: *Self, target: isize, start_opt: ?isize, end_opt: ?isize) void {
            if (self.holey == null) {
                const len: isize = @intCast(self.items.items.len);
                if (len == 0) return;

                // Normalize target
                const norm_target = normalize: {
                    const t = if (target < 0) @max(len + target, 0) else @min(target, len);
                    break :normalize @as(usize, @intCast(t));
                };

                // Normalize start
                const norm_start = normalize: {
                    const s = start_opt orelse 0;
                    const s_norm = if (s < 0) @max(len + s, 0) else @min(s, len);
                    break :normalize @as(usize, @intCast(s_norm));
                };

                // Normalize end
                const norm_end = normalize: {
                    const e = end_opt orelse len;
                    const e_norm = if (e < 0) @max(len + e, 0) else @min(e, len);
                    break :normalize @as(usize, @intCast(e_norm));
                };

                if (norm_start >= norm_end) return;

                const count = norm_end - norm_start;
                const actual_count = @min(count, @as(usize, @intCast(len)) - norm_target);

                const src_start = norm_start;
                const dst_start = norm_target;

                if (src_start == dst_start) return;

                // @memmove handles overlap in either direction, no allocation needed.
                @memmove(
                    self.items.items[dst_start..][0..actual_count],
                    self.items.items[src_start..][0..actual_count],
                );
                return;
            }

            const len_usize = self.length();
            if (len_usize == 0) return;
            const len: isize = @intCast(len_usize);

            const norm_target = normalize: {
                const t = if (target < 0) @max(len + target, 0) else @min(target, len);
                break :normalize @as(usize, @intCast(t));
            };

            const norm_start = normalize: {
                const s = start_opt orelse 0;
                const s_norm = if (s < 0) @max(len + s, 0) else @min(s, len);
                break :normalize @as(usize, @intCast(s_norm));
            };

            const norm_end = normalize: {
                const e = end_opt orelse len;
                const e_norm = if (e < 0) @max(len + e, 0) else @min(e, len);
                break :normalize @as(usize, @intCast(e_norm));
            };

            if (norm_start >= norm_end) return;

            const actual_count = @min(norm_end - norm_start, len_usize - norm_target);
            if (actual_count == 0 or norm_start == norm_target) return;

            if (norm_start < norm_target and norm_target < norm_start + actual_count) {
                var i = actual_count;
                while (i > 0) {
                    i -= 1;
                    const from = norm_start + i;
                    const to = norm_target + i;
                    if (self.getOpt(from)) |val| {
                        self.set(to, val) catch return;
                    } else {
                        self.deleteChecked(to) catch return;
                    }
                }
            } else {
                var i: usize = 0;
                while (i < actual_count) : (i += 1) {
                    const from = norm_start + i;
                    const to = norm_target + i;
                    if (self.getOpt(from)) |val| {
                        self.set(to, val) catch return;
                    } else {
                        self.deleteChecked(to) catch return;
                    }
                }
            }
        }

        /// Check if array is empty
        pub fn isEmpty(self: *const Self) bool {
            return self.length() == 0;
        }

        /// Reserve capacity
        pub fn reserve(self: *Self, additional: usize) !void {
            try self.items.ensureTotalCapacity(self.allocator, self.items.items.len + additional);
        }

        /// Get capacity
        pub fn capacity(self: *const Self) usize {
            return self.items.capacity;
        }

        /// Shrink capacity to fit current length
        pub fn shrinkToFit(self: *Self) void {
            self.items.shrinkAndFree(self.allocator, self.items.items.len);
        }
    };
}
