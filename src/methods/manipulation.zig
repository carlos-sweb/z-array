const std = @import("std");
const Allocator = std.mem.Allocator;
const ZArrayError = @import("../errors.zig").ZArrayError;
const zarray_mod = @import("../zarray.zig");
const stringify = @import("../stringify.zig");
const equality = @import("zequality");

/// Array manipulation methods (slice, splice, concat, reverse, sort, etc.)
pub fn ManipulationMethods(comptime T: type) type {
    return struct {
        const Self = @import("../zarray.zig").ZArray(T);

        /// ECMAScript slice() - Extract section of array using labeled switch
        pub fn slice(self: *const Self, start_opt: ?isize, end_opt: ?isize) !Self {
            var result = Self.init(self.allocator);
            errdefer result.deinit();

            if (self.holey == null) {
                slicer: {
                    if (self.items.items.len == 0) break :slicer;

                    const len: isize = @intCast(self.items.items.len);

                    // Normalize start
                    const norm_start = normalize_start: {
                        const s = start_opt orelse 0;
                        const s_norm = if (s < 0) @max(len + s, 0) else @min(s, len);
                        break :normalize_start @as(usize, @intCast(s_norm));
                    };

                    // Normalize end
                    const norm_end = normalize_end: {
                        const e = end_opt orelse len;
                        const e_norm = if (e < 0) @max(len + e, 0) else @min(e, len);
                        break :normalize_end @as(usize, @intCast(e_norm));
                    };

                    if (norm_start >= norm_end) break :slicer;

                    try result.items.appendSlice(self.allocator, self.items.items[norm_start..norm_end]);
                }

                return result;
            }

            const len_usize = self.length();
            if (len_usize == 0) return result;
            const len: isize = @intCast(len_usize);

            const norm_start = normalize_start: {
                const s = start_opt orelse 0;
                const s_norm = if (s < 0) @max(len + s, 0) else @min(s, len);
                break :normalize_start @as(usize, @intCast(s_norm));
            };

            const norm_end = normalize_end: {
                const e = end_opt orelse len;
                const e_norm = if (e < 0) @max(len + e, 0) else @min(e, len);
                break :normalize_end @as(usize, @intCast(e_norm));
            };

            if (norm_start >= norm_end) return result;

            const slice_len = norm_end - norm_start;
            const dense_end = @min(norm_end, self.items.items.len);
            if (norm_start < dense_end) {
                var i = norm_start;
                while (i < dense_end) : (i += 1) {
                    if (!self.isHoleBitSet(i)) {
                        try result.set(i - norm_start, self.items.items[i]);
                    }
                }
            }
            if (self.holey.?.sparse) |*sp| {
                var it = sp.iterator();
                while (it.next()) |entry| {
                    const k: usize = entry.key_ptr.*;
                    if (k >= norm_start and k < norm_end) {
                        try result.set(k - norm_start, entry.value_ptr.*);
                    }
                }
            }
            if (result.length() < slice_len) {
                try result.setLength(@intCast(slice_len));
            }
            return result;
        }

        /// ECMAScript splice() - Change contents by removing/replacing elements
        pub fn splice(
            self: *Self,
            start: isize,
            delete_count_opt: ?usize,
            items_to_insert: []const T,
        ) !Self {
            var deleted = Self.init(self.allocator);
            errdefer deleted.deinit();

            if (self.holey == null) {
                splicer: {
                    if (self.items.items.len == 0 and start == 0) {
                        try self.items.appendSlice(self.allocator, items_to_insert);
                        break :splicer;
                    }

                    const len: isize = @intCast(self.items.items.len);

                    // Normalize start index
                    const actual_start = normalize: {
                        const s = if (start < 0) @max(len + start, 0) else @min(start, len);
                        break :normalize @as(usize, @intCast(s));
                    };

                    // Calculate delete count
                    const actual_delete = calculate: {
                        const remaining = self.items.items.len - actual_start;
                        const count = delete_count_opt orelse remaining;
                        break :calculate @min(count, remaining);
                    };

                    // Save deleted elements
                    if (actual_delete > 0) {
                        try deleted.items.appendSlice(
                            self.allocator,
                            self.items.items[actual_start..][0..actual_delete],
                        );
                    }

                    // Perform splice operation
                    try self.items.replaceRange(
                        self.allocator,
                        actual_start,
                        actual_delete,
                        items_to_insert,
                    );
                }

                return deleted;
            }

            const h = self.holey.?;
            const len_usize = self.length();
            const len: isize = @intCast(len_usize);

            const actual_start = normalize: {
                const s = if (start < 0) @max(len + start, 0) else @min(start, len);
                break :normalize @as(usize, @intCast(s));
            };

            const remaining = len_usize - actual_start;
            const actual_delete = @min(delete_count_opt orelse remaining, remaining);
            const new_len = len_usize - actual_delete + items_to_insert.len;

            if (new_len != len_usize and !self.isLengthWritable()) {
                return ZArrayError.LengthNotWritable;
            }
            if (new_len > std.math.maxInt(u32)) {
                return ZArrayError.IndexOutOfBounds;
            }

            // Collect deleted range preserving holes and sparse entries
            if (actual_delete > 0) {
                const del_end = actual_start + actual_delete;
                const dense_del_end = @min(del_end, self.items.items.len);
                if (actual_start < dense_del_end) {
                    var i = actual_start;
                    while (i < dense_del_end) : (i += 1) {
                        if (!self.isHoleBitSet(i)) {
                            try deleted.set(i - actual_start, self.items.items[i]);
                        }
                    }
                }
                if (h.sparse) |*sp| {
                    var it = sp.iterator();
                    while (it.next()) |entry| {
                        const k: usize = entry.key_ptr.*;
                        if (k >= actual_start and k < del_end) {
                            try deleted.set(k - actual_start, entry.value_ptr.*);
                        }
                    }
                }
                if (deleted.length() < actual_delete) {
                    try deleted.setLength(@intCast(actual_delete));
                }
            }

            const old_dense_len = self.items.items.len;
            if (actual_start <= old_dense_len) {
                const dense_del = @min(actual_delete, old_dense_len - actual_start);
                const new_dense_len = old_dense_len - dense_del + items_to_insert.len;
                if (h.hole_mask.items.len > 0 and items_to_insert.len > dense_del) {
                    try self.ensureHoleMaskCapacity(new_dense_len);
                }
                try self.items.ensureTotalCapacity(self.allocator, new_dense_len);
                try self.reindexSparseForSplice(actual_start, actual_delete, items_to_insert.len);
                try self.items.replaceRange(self.allocator, actual_start, dense_del, items_to_insert);
                try self.shiftHoleMaskRange(old_dense_len, actual_start, dense_del, items_to_insert.len);
                h.logical_length = @intCast(new_len);
            } else {
                try self.reindexSparseForSplice(actual_start, actual_delete, items_to_insert.len);
                h.logical_length = @intCast(new_len);
                for (items_to_insert, 0..) |item, j| {
                    try self.set(actual_start + j, item);
                }
            }

            return deleted;
        }

        /// ECMAScript toSpliced() - Like splice() but returns the entire resulting
        /// array (not the removed elements) and leaves the original unmodified.
        pub fn toSpliced(
            self: *const Self,
            start: isize,
            delete_count_opt: ?usize,
            items_to_insert: []const T,
        ) !Self {
            var result = try self.clone();
            errdefer result.deinit();
            var removed = try result.splice(start, delete_count_opt, items_to_insert);
            removed.deinit();
            return result;
        }

        /// ECMAScript with(index, value) - Returns a new array with the element at
        /// `index` replaced by `value`. Unlike most of this API (which clamps
        /// out-of-range indices), with() throws on an invalid index per spec
        /// (RangeError in JS), mapped here to ZArrayError.IndexOutOfBounds.
        pub fn with(self: *const Self, index: isize, value: T) ZArrayError!Self {
            if (self.holey == null) {
                const len: isize = @intCast(self.items.items.len);
                const norm_index = if (index < 0) index + len else index;
                if (norm_index < 0 or norm_index >= len) {
                    return ZArrayError.IndexOutOfBounds;
                }

                var result = try self.clone();
                errdefer result.deinit();
                result.items.items[@intCast(norm_index)] = value;
                return result;
            }

            const len: isize = @intCast(self.length());
            const norm_index = if (index < 0) index + len else index;
            if (norm_index < 0 or norm_index >= len) {
                return ZArrayError.IndexOutOfBounds;
            }

            var result = try self.clone();
            errdefer result.deinit();
            try result.set(@intCast(norm_index), value);
            return result;
        }

        /// ECMAScript concat() - Merge arrays
        pub fn concat(self: *const Self, others: []const Self) !Self {
            var result = Self.init(self.allocator);
            errdefer result.deinit();

            var all_dense = (self.holey == null);
            if (all_dense) {
                for (others) |other| {
                    if (other.holey != null) {
                        all_dense = false;
                        break;
                    }
                }
            }

            if (all_dense) {
                // Add current array
                try result.items.appendSlice(self.allocator, self.items.items);

                // Add other arrays
                for (others) |other| {
                    try result.items.appendSlice(self.allocator, other.items.items);
                }

                return result;
            }

            var offset: usize = 0;
            if (self.holey == null) {
                try result.items.appendSlice(self.allocator, self.items.items);
            } else {
                for (self.items.items, 0..) |item, i| {
                    if (!self.isHoleBitSet(i)) {
                        try result.set(offset + i, item);
                    }
                }
                if (self.holey.?.sparse) |*sp| {
                    var it = sp.iterator();
                    while (it.next()) |entry| {
                        try result.set(offset + entry.key_ptr.*, entry.value_ptr.*);
                    }
                }
            }
            offset += self.length();

            for (others) |*other| {
                if (other.holey == null) {
                    for (other.items.items, 0..) |item, i| {
                        try result.set(offset + i, item);
                    }
                } else {
                    for (other.items.items, 0..) |item, i| {
                        if (!other.isHoleBitSet(i)) {
                            try result.set(offset + i, item);
                        }
                    }
                    if (other.holey.?.sparse) |*sp| {
                        var it = sp.iterator();
                        while (it.next()) |entry| {
                            try result.set(offset + entry.key_ptr.*, entry.value_ptr.*);
                        }
                    }
                }
                offset += other.length();
            }

            if (result.length() < offset) {
                try result.setLength(@intCast(offset));
            }

            return result;
        }

        /// ECMAScript reverse() - Reverse array in place
        pub fn reverse(self: *Self) void {
            if (self.holey == null) {
                if (self.items.items.len <= 1) return;
                std.mem.reverse(T, self.items.items);
                return;
            }

            const len = self.length();
            if (len <= 1) return;
            const h = self.holey.?;

            if (self.items.items.len == len and h.sparse == null) {
                if (h.hole_mask.items.len > 0) {
                    self.ensureHoleMaskCapacity(len) catch return;
                }
                var lo: usize = 0;
                var hi: usize = len - 1;
                while (lo < hi) : ({
                    lo += 1;
                    hi -= 1;
                }) {
                    const lo_hole = self.isHoleBitSet(lo);
                    const hi_hole = self.isHoleBitSet(hi);
                    std.mem.swap(T, &self.items.items[lo], &self.items.items[hi]);
                    if (lo_hole != hi_hole) {
                        if (hi_hole) {
                            h.hole_mask.items[lo >> 6] |= (@as(u64, 1) << @intCast(lo & 63));
                            self.clearHoleBit(hi);
                        } else {
                            self.clearHoleBit(lo);
                            h.hole_mask.items[hi >> 6] |= (@as(u64, 1) << @intCast(hi & 63));
                        }
                    }
                }
                return;
            }

            const PresentEntry = struct { idx: usize, val: T };
            var present: std.ArrayListUnmanaged(PresentEntry) = .empty;
            defer present.deinit(self.allocator);

            for (self.items.items, 0..) |item, i| {
                if (!self.isHoleBitSet(i)) {
                    present.append(self.allocator, .{ .idx = i, .val = item }) catch return;
                }
            }
            if (h.sparse) |*sp| {
                var it = sp.iterator();
                while (it.next()) |kv| {
                    present.append(self.allocator, .{ .idx = kv.key_ptr.*, .val = kv.value_ptr.* }) catch return;
                }
            }

            self.items.clearRetainingCapacity();
            h.hole_mask.clearRetainingCapacity();
            if (h.sparse) |*sp| {
                sp.clearRetainingCapacity();
            }
            h.logical_length = @intCast(len);
            h.is_holey = present.items.len < len;

            for (present.items) |entry| {
                const new_idx = len - 1 - entry.idx;
                self.set(new_idx, entry.val) catch return;
            }
        }

        /// ECMAScript sort() - Sort array in place using labeled switch
        pub fn sort(
            self: *Self,
            context: anytype,
            comptime compareFn: fn (@TypeOf(context), T, T) bool,
        ) void {
            sorter: {
                if (self.items.items.len <= 1) break :sorter;

                const Context = struct {
                    user_context: @TypeOf(context),

                    pub fn lessThan(ctx: @This(), a: T, b: T) bool {
                        return compareFn(ctx.user_context, a, b);
                    }
                };

                const ctx = Context{ .user_context = context };
                std.mem.sort(T, self.items.items, ctx, Context.lessThan);
            }
        }

        /// ECMAScript toReversed() - Like reverse() but returns a new array, leaving
        /// the original unmodified.
        pub fn toReversed(self: *const Self) !Self {
            var result = try self.clone();
            errdefer result.deinit();
            result.reverse();
            return result;
        }

        /// ECMAScript toSorted() - Like sort() but returns a new array, leaving the
        /// original unmodified.
        pub fn toSorted(
            self: *const Self,
            context: anytype,
            comptime compareFn: fn (@TypeOf(context), T, T) bool,
        ) !Self {
            var result = try self.clone();
            errdefer result.deinit();
            result.sort(context, compareFn);
            return result;
        }

        /// ECMAScript join() - Join elements into string
        pub fn join(self: *const Self, separator: []const u8, allocator: Allocator) ![]u8 {
            if (self.holey == null) {
                if (self.items.items.len == 0) return try allocator.dupe(u8, "");

                var list: std.ArrayList(u8) = .empty;
                errdefer list.deinit(allocator);

                for (self.items.items, 0..) |item, i| {
                    if (i > 0) {
                        try list.appendSlice(allocator, separator);
                    }
                    try stringify.appendStringified(T, .plain, allocator, &list, item);
                }

                return list.toOwnedSlice(allocator);
            }

            const len = self.length();
            if (len == 0) return try allocator.dupe(u8, "");

            var list: std.ArrayList(u8) = .empty;
            errdefer list.deinit(allocator);

            var i: usize = 0;
            while (i < len) : (i += 1) {
                if (i > 0) {
                    try list.appendSlice(allocator, separator);
                }
                if (self.getOpt(i)) |item| {
                    try stringify.appendStringified(T, .plain, allocator, &list, item);
                }
            }

            return list.toOwnedSlice(allocator);
        }

        /// Like join(), but stringifies each element through a caller-supplied
        /// function instead of duck-typing T.toString()/toLocaleString() (see
        /// stringify.zig). For a T whose "how do I become a string" isn't a
        /// property of the value alone -- e.g. an embedder's tagged-union
        /// value type where stringification needs access to the embedder's
        /// own coercion rules -- this lets the caller supply that logic
        /// without T itself growing a toString() method. Comptime callback,
        /// same shape as map()/filter()/sort()'s callback parameter.
        pub fn joinWith(
            self: *const Self,
            separator: []const u8,
            allocator: Allocator,
            context: anytype,
            comptime stringifyFn: fn (@TypeOf(context), T, Allocator) anyerror![]u8,
        ) ![]u8 {
            if (self.holey == null) {
                if (self.items.items.len == 0) return try allocator.dupe(u8, "");

                var list: std.ArrayList(u8) = .empty;
                errdefer list.deinit(allocator);

                for (self.items.items, 0..) |item, i| {
                    if (i > 0) {
                        try list.appendSlice(allocator, separator);
                    }
                    const s = try stringifyFn(context, item, allocator);
                    defer allocator.free(s);
                    try list.appendSlice(allocator, s);
                }

                return list.toOwnedSlice(allocator);
            }

            const len = self.length();
            if (len == 0) return try allocator.dupe(u8, "");

            var list: std.ArrayList(u8) = .empty;
            errdefer list.deinit(allocator);

            var i: usize = 0;
            while (i < len) : (i += 1) {
                if (i > 0) {
                    try list.appendSlice(allocator, separator);
                }
                if (self.getOpt(i)) |item| {
                    const s = try stringifyFn(context, item, allocator);
                    defer allocator.free(s);
                    try list.appendSlice(allocator, s);
                }
            }

            return list.toOwnedSlice(allocator);
        }

        /// ECMAScript toString() - equivalent to join(",")
        pub fn toString(self: *const Self, allocator: Allocator) ![]u8 {
            return self.join(",", allocator);
        }

        /// ECMAScript toLocaleString() - like join(",") but uses T.toLocaleString() per
        /// element when available. No locale database exists in Zig std, so without a
        /// custom toLocaleString on T this is functionally identical to toString().
        pub fn toLocaleString(self: *const Self, allocator: Allocator) ![]u8 {
            if (self.holey == null) {
                if (self.items.items.len == 0) return try allocator.dupe(u8, "");

                var list: std.ArrayList(u8) = .empty;
                errdefer list.deinit(allocator);

                for (self.items.items, 0..) |item, i| {
                    if (i > 0) {
                        try list.appendSlice(allocator, ",");
                    }
                    try stringify.appendStringified(T, .locale, allocator, &list, item);
                }

                return list.toOwnedSlice(allocator);
            }

            const len = self.length();
            if (len == 0) return try allocator.dupe(u8, "");

            var list: std.ArrayList(u8) = .empty;
            errdefer list.deinit(allocator);

            var i: usize = 0;
            while (i < len) : (i += 1) {
                if (i > 0) {
                    try list.appendSlice(allocator, ",");
                }
                if (self.getOpt(i)) |item| {
                    try stringify.appendStringified(T, .locale, allocator, &list, item);
                }
            }

            return list.toOwnedSlice(allocator);
        }

        /// Type resulting from flattening X by `depth` levels of ZArray nesting.
        /// If X isn't a ZArray(U) or depth reaches 0, stops and returns X unchanged
        /// (mirrors JS: flattening a non-array element is a no-op).
        pub fn FlattenType(comptime X: type, comptime depth: usize) type {
            if (depth == 0) return X;
            if (zarray_mod.isZArray(X)) {
                return FlattenType(X.ZArrayElementType, depth - 1);
            }
            return X;
        }

        fn flattenInto(
            comptime R: type,
            comptime X: type,
            comptime depth: usize,
            allocator: Allocator,
            items: []const X,
            out: *zarray_mod.ZArray(R),
        ) !void {
            if (depth == 0 or X == R) {
                try out.items.appendSlice(allocator, items);
                return;
            }
            for (items) |sub_arr| {
                try flattenInto(R, X.ZArrayElementType, depth - 1, allocator, sub_arr.items.items, out);
            }
        }

        /// Total ZArray nesting depth of T, computed entirely at comptime from the type.
        fn ZArrayNestingDepth(comptime X: type) usize {
            if (zarray_mod.isZArray(X)) return 1 + ZArrayNestingDepth(X.ZArrayElementType);
            return 0;
        }

        /// ECMAScript flat(depth) - Flatten nested ZArrays by `depth` levels. Zig has no
        /// default parameters, so depth is required here (unlike JS's flat(depth = 1));
        /// see flatShallow()/flatDeep() for the common cases.
        pub fn flat(self: *const Self, comptime depth: usize) !zarray_mod.ZArray(FlattenType(T, depth)) {
            const R = comptime FlattenType(T, depth);
            var result = zarray_mod.ZArray(R).init(self.allocator);
            errdefer result.deinit();
            try flattenInto(R, T, depth, self.allocator, self.items.items, &result);
            return result;
        }

        /// Equivalent to JS's `arr.flat()` (default depth = 1).
        pub fn flatShallow(self: *const Self) !zarray_mod.ZArray(FlattenType(T, 1)) {
            return self.flat(1);
        }

        /// Equivalent to JS's `arr.flat(Infinity)`: flattens every ZArray nesting level
        /// that structurally exists in T (computed at comptime, so no infinite recursion).
        pub fn flatDeep(self: *const Self) !zarray_mod.ZArray(FlattenType(T, ZArrayNestingDepth(T))) {
            return self.flat(comptime ZArrayNestingDepth(T));
        }

        /// Remove element at index
        pub fn remove(self: *Self, index: usize) ZArrayError!T {
            if (self.holey == null) {
                if (index >= self.items.items.len) {
                    return ZArrayError.IndexOutOfBounds;
                }
                return self.items.orderedRemove(index);
            }
            const len = self.length();
            if (index >= len) return ZArrayError.IndexOutOfBounds;
            if (!self.isLengthWritable()) return ZArrayError.LengthNotWritable;

            const h = self.holey.?;
            const val = self.get(index);
            const old_dense_len = self.items.items.len;
            try self.reindexSparseForSplice(index, 1, 0);
            if (index < old_dense_len) {
                _ = self.items.orderedRemove(index);
                self.shiftHoleMaskLeft(old_dense_len, index, 1);
            }
            h.logical_length = @intCast(len - 1);
            return val;
        }

        /// Remove element at index (swap with last for O(1))
        pub fn swapRemove(self: *Self, index: usize) ZArrayError!T {
            if (self.holey == null) {
                if (index >= self.items.items.len) {
                    return ZArrayError.IndexOutOfBounds;
                }
                return self.items.swapRemove(index);
            }
            const len = self.length();
            if (index >= len) return ZArrayError.IndexOutOfBounds;
            if (!self.isLengthWritable()) return ZArrayError.LengthNotWritable;

            const removed_val = self.get(index);
            const last_idx = len - 1;
            if (index == last_idx) {
                _ = self.pop();
                return removed_val;
            }
            const last_opt = self.getOpt(last_idx);
            _ = self.pop();
            if (last_opt) |last_val| {
                try self.set(index, last_val);
            } else {
                try self.deleteChecked(index);
            }
            return removed_val;
        }

        /// Insert element at index
        pub fn insert(self: *Self, index: usize, value: T) ZArrayError!void {
            if (self.holey == null) {
                if (index > self.items.items.len) {
                    return ZArrayError.IndexOutOfBounds;
                }
                try self.items.insert(self.allocator, index, value);
                return;
            }
            const len = self.length();
            if (index > len) return ZArrayError.IndexOutOfBounds;
            if (!self.isLengthWritable()) return ZArrayError.LengthNotWritable;

            const new_len = len + 1;
            if (new_len > std.math.maxInt(u32)) return ZArrayError.IndexOutOfBounds;

            const h = self.holey.?;
            const old_dense_len = self.items.items.len;
            if (index <= old_dense_len) {
                if (h.hole_mask.items.len > 0) {
                    try self.ensureHoleMaskCapacity(old_dense_len + 1);
                }
                try self.items.ensureTotalCapacity(self.allocator, old_dense_len + 1);
                try self.reindexSparseForSplice(index, 0, 1);
                try self.items.insert(self.allocator, index, value);
                try self.shiftHoleMaskRange(old_dense_len, index, 0, 1);
                h.logical_length = @intCast(new_len);
            } else {
                try self.reindexSparseForSplice(index, 0, 1);
                h.logical_length = @intCast(new_len);
                try self.set(index, value);
            }
        }

        /// Extend array with slice
        pub fn extend(self: *Self, slc: []const T) !void {
            if (self.holey == null) {
                try self.items.appendSlice(self.allocator, slc);
                return;
            }
            if (slc.len == 0) return;
            if (!self.isLengthWritable()) return ZArrayError.LengthNotWritable;

            const cur_len = self.length();
            if (cur_len + slc.len > std.math.maxInt(u32)) return ZArrayError.IndexOutOfBounds;

            const h = self.holey.?;
            if (h.sparse == null and cur_len == self.items.items.len) {
                try self.items.appendSlice(self.allocator, slc);
                h.logical_length = @intCast(self.items.items.len);
                return;
            }
            for (slc, 0..) |item, i| {
                try self.set(cur_len + i, item);
            }
        }

        /// Remove duplicates while preserving order using labeled switch
        pub fn unique(self: *const Self) !Self {
            var result = Self.init(self.allocator);
            errdefer result.deinit();

            uniquer: {
                if (self.items.items.len == 0) break :uniquer;

                // SameValueZero + content hashing (not std.AutoHashMap's pointer
                // identity), so e.g. ZArray([]const u8) dedupes by string content.
                var seen = std.HashMap(
                    T,
                    void,
                    equality.HashContext(T),
                    std.hash_map.default_max_load_percentage,
                ).init(self.allocator);
                defer seen.deinit();

                for (self.items.items) |item| {
                    const entry = try seen.getOrPut(item);
                    if (!entry.found_existing) {
                        try result.items.append(self.allocator, item);
                    }
                }
            }

            return result;
        }

        /// Rotate array left by n positions using labeled blocks
        pub fn rotateLeft(self: *Self, n: usize) void {
            rotator: {
                if (self.items.items.len <= 1 or n == 0) break :rotator;

                const actual_n = n % self.items.items.len;
                if (actual_n == 0) break :rotator;

                std.mem.rotate(T, self.items.items, actual_n);
            }
        }

        /// Rotate array right by n positions
        pub fn rotateRight(self: *Self, n: usize) void {
            rotator: {
                if (self.items.items.len <= 1 or n == 0) break :rotator;

                const actual_n = n % self.items.items.len;
                if (actual_n == 0) break :rotator;

                const left_rotation = self.items.items.len - actual_n;
                std.mem.rotate(T, self.items.items, left_rotation);
            }
        }

        /// Shuffle array randomly
        pub fn shuffle(self: *Self, random: std.Random) void {
            shuffler: {
                if (self.items.items.len <= 1) break :shuffler;

                random.shuffle(T, self.items.items);
            }
        }
    };
}
