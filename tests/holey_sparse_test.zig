const std = @import("std");
const testing = std.testing;
const zarray = @import("zarray");
const ZArray = zarray.ZArray;
const ZArrayError = zarray.ZArrayError;

test "setLength shrink clears hole_mask bits across 64-bit word boundaries (no ghost holes on extend/splice/unshift)" {
    var arr = ZArray(i32).init(testing.allocator);
    defer arr.deinit();

    var i: i32 = 0;
    while (i < 100) : (i += 1) {
        _ = try arr.push(i + 1);
    }

    // Create holes across word 0 and word 1
    try arr.deleteChecked(10);
    try arr.deleteChecked(63);
    try arr.deleteChecked(64);
    try arr.deleteChecked(70);
    try arr.deleteChecked(99);

    // Shrink to 65: word 1 must keep bit 0 (index 64) and clear bits >= 1 (70, 99)
    try arr.setLength(65);
    try testing.expectEqual(@as(usize, 65), arr.length());
    try testing.expect(arr.isHole(10));
    try testing.expect(arr.isHole(63));
    try testing.expect(arr.isHole(64));

    // Grow back via extend: indices 65..99 must NOT be ghost holes
    const ext = [_]i32{ 1000, 1001, 1002, 1003, 1004, 1005, 1006, 1007, 1008, 1009 };
    try arr.extend(&ext);
    try testing.expectEqual(@as(usize, 75), arr.length());
    try testing.expect(arr.isHole(64));
    try testing.expect(!arr.isHole(70));
    try testing.expectEqual(@as(?i32, 1005), arr.getOpt(70));

    // Shrink below word 0 holes (to 5) and grow via splice and unshift
    try arr.setLength(5);
    try testing.expectEqual(@as(usize, 5), arr.length());
    try testing.expectEqual(@as(usize, 1), arr.holey.?.hole_mask.items.len);

    var removed = try arr.splice(5, 0, &[_]i32{ 50, 51, 52, 53, 54, 55, 56, 57 });
    defer removed.deinit();
    try testing.expectEqual(@as(usize, 13), arr.length());
    try testing.expect(!arr.isHole(10));
    try testing.expectEqual(@as(?i32, 55), arr.getOpt(10));

    _ = try arr.unshift(999);
    try testing.expectEqual(@as(usize, 14), arr.length());
    try testing.expect(!arr.isHole(10));
    try testing.expect(!arr.isHole(11));
    try testing.expectEqual(@as(?i32, 999), arr.getOpt(0));
    try testing.expectEqual(@as(?i32, 55), arr.getOpt(11));
}

test "set respects isLengthWritable(false) without mutating" {
    var arr = try ZArray(i32).fromSlice(testing.allocator, &[_]i32{ 10, 20, 30 });
    defer arr.deinit();

    try arr.deleteChecked(1);
    try arr.setLengthWritable(false);

    // Out-of-bounds set must fail with LengthNotWritable and not mutate
    try testing.expectError(ZArrayError.LengthNotWritable, arr.set(3, 40));
    try testing.expectError(ZArrayError.LengthNotWritable, arr.set(5000, 99));
    try testing.expectError(ZArrayError.LengthNotWritable, arr.push(40));
    try testing.expectError(ZArrayError.LengthNotWritable, arr.unshift(0));
    try testing.expectError(ZArrayError.LengthNotWritable, arr.extend(&[_]i32{40}));
    try testing.expectError(ZArrayError.LengthNotWritable, arr.insert(0, 1));
    try testing.expectError(ZArrayError.LengthNotWritable, arr.remove(0));
    try testing.expectError(ZArrayError.LengthNotWritable, arr.swapRemove(0));
    try testing.expectError(ZArrayError.LengthNotWritable, arr.setLength(10));
    try testing.expectError(ZArrayError.LengthNotWritable, arr.splice(0, 1, &[_]i32{}));
    try testing.expectEqual(@as(usize, 3), arr.length());

    // In-bounds set (including filling a hole) must still succeed
    try arr.set(1, 25);
    try testing.expect(!arr.isHole(1));
    try testing.expectEqual(@as(?i32, 25), arr.getOpt(1));

    // In-place splice that keeps length unchanged is allowed
    var rep = try arr.splice(0, 1, &[_]i32{11});
    defer rep.deinit();
    try testing.expectEqual(@as(?i32, 11), arr.getOpt(0));
}

test "deleteChecked is atomic on OOM and never corrupts slots" {
    var base = try ZArray(i32).fromSlice(testing.allocator, &[_]i32{ 11, 22, 33 });
    defer base.deinit();

    // Force OOM on the first allocation inside deleteChecked (allocating HoleyState)
    var fail_alloc_0 = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    base.allocator = fail_alloc_0.allocator();
    try testing.expectError(ZArrayError.OutOfMemory, base.deleteChecked(1));
    base.allocator = testing.allocator;

    // Slot 1 must remain intact and non-hole
    try testing.expect(!base.isHole(1));
    try testing.expectEqual(@as(?i32, 22), base.getOpt(1));

    // Force OOM on the second allocation (allocating hole_mask after HoleyState succeeds)
    var arr2 = try ZArray(i32).fromSlice(testing.allocator, &[_]i32{ 11, 22, 33 });
    defer arr2.deinit();

    var fail_alloc_1 = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    arr2.allocator = fail_alloc_1.allocator();
    try testing.expectError(ZArrayError.OutOfMemory, arr2.deleteChecked(1));
    arr2.allocator = testing.allocator;

    // Slot 1 must NOT have been zeroed when hole_mask allocation failed
    try testing.expect(!arr2.isHole(1));
    try testing.expectEqual(@as(?i32, 22), arr2.getOpt(1));

    // Non-failing delete wrapper also preserves slot on OOM
    var fail_alloc_2 = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    arr2.allocator = fail_alloc_2.allocator();
    arr2.delete(2);
    arr2.allocator = testing.allocator;
    try testing.expect(!arr2.isHole(2));
    try testing.expectEqual(@as(?i32, 33), arr2.getOpt(2));
}

test "pop, shift, unshift, unshiftMany on holey and sparse arrays" {
    // 1. Dense-holey + trailing holes + sparse (> MAX_DENSE_GAP)
    var arr = try ZArray(i32).fromSlice(testing.allocator, &[_]i32{ 10, 20, 30 });
    defer arr.deinit();
    try arr.deleteChecked(1); // [10, <hole>, 30]
    try arr.set(2000, 999); // sparse key 2000, logical_length = 2001
    try arr.setLength(2003); // trailing holes at 2001, 2002

    // pop trailing holes
    try testing.expectEqual(@as(?i32, null), arr.pop());
    try testing.expectEqual(@as(usize, 2002), arr.length());
    try testing.expectEqual(@as(?i32, null), arr.pop());
    try testing.expectEqual(@as(usize, 2001), arr.length());

    // pop sparse element at 2000
    try testing.expectEqual(@as(?i32, 999), arr.pop());
    try testing.expectEqual(@as(usize, 2000), arr.length());
    try testing.expect(arr.isHole(1999));

    // Re-add sparse element at 2005 and test shift/unshift/unshiftMany
    try arr.set(2005, 777); // length = 2006
    try testing.expectEqual(@as(?i32, 10), arr.shift());
    try testing.expectEqual(@as(usize, 2005), arr.length());
    try testing.expect(arr.isHole(0)); // former index 1 hole shifted to 0
    try testing.expectEqual(@as(?i32, 30), arr.getOpt(1));
    try testing.expectEqual(@as(?i32, 777), arr.getOpt(2004));
    try testing.expect(arr.isHole(2005));

    // shift a hole
    try testing.expectEqual(@as(?i32, null), arr.shift());
    try testing.expectEqual(@as(usize, 2004), arr.length());
    try testing.expectEqual(@as(?i32, 30), arr.getOpt(0));
    try testing.expectEqual(@as(?i32, 777), arr.getOpt(2003));

    // unshift single and multiple values
    const len1 = try arr.unshift(5);
    try testing.expectEqual(@as(usize, 2005), len1);
    try testing.expectEqual(@as(?i32, 5), arr.getOpt(0));
    try testing.expectEqual(@as(?i32, 30), arr.getOpt(1));
    try testing.expectEqual(@as(?i32, 777), arr.getOpt(2004));

    const len2 = try arr.unshiftMany(&[_]i32{ 1, 2, 3 });
    try testing.expectEqual(@as(usize, 2008), len2);
    try testing.expectEqual(@as(?i32, 1), arr.getOpt(0));
    try testing.expectEqual(@as(?i32, 3), arr.getOpt(2));
    try testing.expectEqual(@as(?i32, 5), arr.getOpt(3));
    try testing.expectEqual(@as(?i32, 30), arr.getOpt(4));
    try testing.expectEqual(@as(?i32, 777), arr.getOpt(2007));

    // 2. shift on sparse array with leading hole and with key 0 in sparse map
    var sp_only = try ZArray(i32).initWithLength(testing.allocator, 2);
    defer sp_only.deinit();
    try sp_only.set(2000, 42);
    try sp_only.set(2001, 43);
    try testing.expectEqual(@as(?i32, null), sp_only.shift());
    try testing.expectEqual(@as(usize, 2001), sp_only.length());
    try testing.expectEqual(@as(?i32, 42), sp_only.getOpt(1999));
    try testing.expectEqual(@as(?i32, 43), sp_only.getOpt(2000));

    var sp2 = ZArray(i32).init(testing.allocator);
    defer sp2.deinit();
    try sp2.set(2000, 100); // forces sparse map with items.len == 0
    try sp2.set(0, 55); // goes into sparse map because sparse != null and items.len == 0
    try sp2.set(1, 66);
    try testing.expectEqual(@as(?i32, 55), sp2.shift());
    try testing.expectEqual(@as(usize, 2000), sp2.length());
    try testing.expectEqual(@as(?i32, 66), sp2.getOpt(0));
    try testing.expectEqual(@as(?i32, 100), sp2.getOpt(1999));
}

test "splice, remove, swapRemove, insert, extend on holey and sparse arrays" {
    var arr = try ZArray(i32).fromSlice(testing.allocator, &[_]i32{ 1, 2, 3, 4 });
    defer arr.deinit();
    try arr.deleteChecked(1); // [1, <hole>, 3, 4]
    try arr.set(2000, 88); // length = 2001

    // splice deleting hole + value, inserting 3 values
    var del1 = try arr.splice(1, 2, &[_]i32{ 20, 21, 22 });
    defer del1.deinit();
    try testing.expectEqual(@as(usize, 2), del1.length());
    try testing.expect(del1.isHole(0));
    try testing.expectEqual(@as(?i32, 3), del1.getOpt(1));

    try testing.expectEqual(@as(usize, 2002), arr.length());
    try testing.expectEqual(@as(?i32, 1), arr.getOpt(0));
    try testing.expectEqual(@as(?i32, 20), arr.getOpt(1));
    try testing.expectEqual(@as(?i32, 21), arr.getOpt(2));
    try testing.expectEqual(@as(?i32, 22), arr.getOpt(3));
    try testing.expectEqual(@as(?i32, 4), arr.getOpt(4));
    try testing.expectEqual(@as(?i32, 88), arr.getOpt(2001));

    // splice inside the sparse region (> items.len)
    var del2 = try arr.splice(2000, 2, &[_]i32{ 90, 91, 92 });
    defer del2.deinit();
    try testing.expectEqual(@as(usize, 2), del2.length());
    try testing.expect(del2.isHole(0));
    try testing.expectEqual(@as(?i32, 88), del2.getOpt(1));
    try testing.expectEqual(@as(usize, 2003), arr.length());
    try testing.expectEqual(@as(?i32, 90), arr.getOpt(2000));
    try testing.expectEqual(@as(?i32, 91), arr.getOpt(2001));
    try testing.expectEqual(@as(?i32, 92), arr.getOpt(2002));

    // insert in dense and sparse regions
    try arr.insert(1, 15);
    try testing.expectEqual(@as(usize, 2004), arr.length());
    try testing.expectEqual(@as(?i32, 15), arr.getOpt(1));
    try testing.expectEqual(@as(?i32, 92), arr.getOpt(2003));

    try arr.insert(2002, 905);
    try testing.expectEqual(@as(usize, 2005), arr.length());
    try testing.expectEqual(@as(?i32, 905), arr.getOpt(2002));
    try testing.expectEqual(@as(?i32, 92), arr.getOpt(2004));

    // remove in dense region
    const rem_val = try arr.remove(1);
    try testing.expectEqual(@as(i32, 15), rem_val);
    try testing.expectEqual(@as(usize, 2004), arr.length());
    try testing.expectEqual(@as(?i32, 92), arr.getOpt(2003));

    // swapRemove swaps sparse last element into dense slot
    const sw = try arr.swapRemove(0);
    try testing.expectEqual(@as(i32, 1), sw);
    try testing.expectEqual(@as(usize, 2003), arr.length());
    try testing.expectEqual(@as(?i32, 92), arr.getOpt(0));

    // extend on trailing-hole array must preserve trailing holes
    var trailing = try ZArray(i32).initWithLength(testing.allocator, 4);
    defer trailing.deinit();
    try trailing.extend(&[_]i32{ 7, 8 });
    try testing.expectEqual(@as(usize, 6), trailing.length());
    try testing.expect(trailing.isHole(0));
    try testing.expect(trailing.isHole(3));
    try testing.expectEqual(@as(?i32, 7), trailing.getOpt(4));
    try testing.expectEqual(@as(?i32, 8), trailing.getOpt(5));
}

test "fill, copyWithin, slice, concat, reverse, toReversed, with on holey/sparse arrays" {
    // fill clears hole bits and writes trailing/sparse positions
    var a = try ZArray(i32).initWithLength(testing.allocator, 5);
    defer a.deinit();
    a.fill(7, 1, 4);
    try testing.expect(a.isHole(0));
    try testing.expectEqual(@as(?i32, 7), a.getOpt(1));
    try testing.expectEqual(@as(?i32, 7), a.getOpt(3));
    try testing.expect(a.isHole(4));

    // copyWithin overlapping forward & backward preserves holes
    var cw = try ZArray(i32).fromSlice(testing.allocator, &[_]i32{ 1, 2, 3, 4 });
    defer cw.deinit();
    try cw.deleteChecked(1); // [1, <hole>, 3, 4]
    cw.copyWithin(1, 0, 3); // backward overlap -> [1, 1, <hole>, 3]
    try testing.expectEqual(@as(?i32, 1), cw.getOpt(0));
    try testing.expectEqual(@as(?i32, 1), cw.getOpt(1));
    try testing.expect(cw.isHole(2));
    try testing.expectEqual(@as(?i32, 3), cw.getOpt(3));

    cw.copyWithin(0, 1, 4); // forward overlap -> [1, <hole>, 3, 3]
    try testing.expectEqual(@as(?i32, 1), cw.getOpt(0));
    try testing.expect(cw.isHole(1));
    try testing.expectEqual(@as(?i32, 3), cw.getOpt(2));
    try testing.expectEqual(@as(?i32, 3), cw.getOpt(3));

    // slice preserves holes and sparse elements
    var sp = try ZArray(i32).fromSlice(testing.allocator, &[_]i32{ 10, 20 });
    defer sp.deinit();
    try sp.deleteChecked(0); // [<hole>, 20]
    try sp.set(2000, 99); // length = 2001
    try sp.setLength(2003); // trailing holes at 2001, 2002

    var sl = try sp.slice(1999, 2003);
    defer sl.deinit();
    try testing.expectEqual(@as(usize, 4), sl.length());
    try testing.expect(sl.isHole(0));
    try testing.expectEqual(@as(?i32, 99), sl.getOpt(1));
    try testing.expect(sl.isHole(2));
    try testing.expect(sl.isHole(3));

    // concat preserves holes across dense + holey + sparse inputs
    var dense = try ZArray(i32).fromSlice(testing.allocator, &[_]i32{ 1, 2 });
    defer dense.deinit();
    var merged = try dense.concat(&[_]ZArray(i32){sl});
    defer merged.deinit();
    try testing.expectEqual(@as(usize, 6), merged.length());
    try testing.expectEqual(@as(?i32, 1), merged.getOpt(0));
    try testing.expectEqual(@as(?i32, 2), merged.getOpt(1));
    try testing.expect(merged.isHole(2));
    try testing.expectEqual(@as(?i32, 99), merged.getOpt(3));
    try testing.expect(merged.isHole(4));
    try testing.expect(merged.isHole(5));

    // reverse & toReversed on dense-holey and sparse arrays
    var rev = try merged.toReversed();
    defer rev.deinit();
    try testing.expectEqual(@as(usize, 6), rev.length());
    try testing.expect(rev.isHole(0));
    try testing.expect(rev.isHole(1));
    try testing.expectEqual(@as(?i32, 99), rev.getOpt(2));
    try testing.expect(rev.isHole(3));
    try testing.expectEqual(@as(?i32, 2), rev.getOpt(4));
    try testing.expectEqual(@as(?i32, 1), rev.getOpt(5));

    // reverse on sparse array
    var sp_rev = try sp.toReversed();
    defer sp_rev.deinit();
    try testing.expectEqual(@as(usize, 2003), sp_rev.length());
    try testing.expect(sp_rev.isHole(0));
    try testing.expect(sp_rev.isHole(1));
    try testing.expectEqual(@as(?i32, 99), sp_rev.getOpt(2));
    try testing.expectEqual(@as(?i32, 20), sp_rev.getOpt(2001));
    try testing.expect(sp_rev.isHole(2002));

    // with on sparse array (positive, negative, OOB)
    var w1 = try sp.with(-1, 555);
    defer w1.deinit();
    try testing.expectEqual(@as(usize, 2003), w1.length());
    try testing.expectEqual(@as(?i32, 555), w1.getOpt(2002));
    try testing.expect(sp.isHole(2002)); // original unchanged
    try testing.expectError(ZArrayError.IndexOutOfBounds, sp.with(2003, 1));
    try testing.expectError(ZArrayError.IndexOutOfBounds, sp.with(-2004, 1));
}

test "search, iteration, and iterators on holey and sparse arrays" {
    var arr = try ZArray(i32).fromSlice(testing.allocator, &[_]i32{ 10, 20, 30 });
    defer arr.deinit();
    try arr.deleteChecked(1); // [10, <hole>, 30]
    try arr.set(1500, 40); // sparse entry, length = 1501
    try arr.setLength(1503); // trailing holes at 1501, 1502

    // indexOf / lastIndexOf skip holes (0 is defaultElement, NOT present)
    try testing.expectEqual(@as(?usize, null), arr.indexOf(0, null));
    try testing.expectEqual(@as(?usize, null), arr.lastIndexOf(0, null));
    try testing.expectEqual(@as(?usize, 1500), arr.indexOf(40, null));
    try testing.expectEqual(@as(?usize, 1500), arr.lastIndexOf(40, null));
    try testing.expectEqual(@as(?usize, 2), arr.lastIndexOf(30, 100));

    // includes treats holes as defaultElement() (0 for i32)
    try testing.expect(arr.includes(0, null));
    try testing.expect(arr.includes(40, 1000));
    try testing.expect(!arr.includes(999, null));

    // some / every skip holes
    const isPositive = struct {
        fn f(_: void, v: i32, _: usize) bool {
            return v > 0;
        }
    }.f;
    const isZero = struct {
        fn f(_: void, v: i32, _: usize) bool {
            return v == 0;
        }
    }.f;
    try testing.expect(arr.every({}, isPositive));
    try testing.expect(!arr.some({}, isZero));

    // find / findIndex / findLast / findLastIndex visit holes as defaultElement()
    try testing.expectEqual(@as(?i32, 0), arr.find({}, isZero));
    try testing.expectEqual(@as(?usize, 1), arr.findIndex({}, isZero));
    try testing.expectEqual(@as(?i32, 0), arr.findLast({}, isZero));
    try testing.expectEqual(@as(?usize, 1502), arr.findLastIndex({}, isZero));

    // forEach skips holes
    const Acc = struct { sum: i32 = 0, count: usize = 0 };
    var acc = Acc{};
    arr.forEach(&acc, struct {
        fn f(ctx: *Acc, v: i32, _: usize) void {
            ctx.sum += v;
            ctx.count += 1;
        }
    }.f);
    try testing.expectEqual(@as(usize, 3), acc.count);
    try testing.expectEqual(@as(i32, 80), acc.sum);

    // map skips holes and preserves holes + logical length
    var mapped = try arr.map(i32, {}, struct {
        fn f(_: void, v: i32, _: usize) i32 {
            return v * 2;
        }
    }.f);
    defer mapped.deinit();
    try testing.expectEqual(@as(usize, 1503), mapped.length());
    try testing.expectEqual(@as(?i32, 20), mapped.getOpt(0));
    try testing.expect(mapped.isHole(1));
    try testing.expectEqual(@as(?i32, 60), mapped.getOpt(2));
    try testing.expectEqual(@as(?i32, 80), mapped.getOpt(1500));
    try testing.expect(mapped.isHole(1502));

    // filter skips holes and returns dense array
    var filtered = try arr.filter({}, isPositive);
    defer filtered.deinit();
    try testing.expectEqual(@as(usize, 3), filtered.length());
    try testing.expectEqualSlices(i32, &[_]i32{ 10, 30, 40 }, filtered.toSlice());

    // reduce & reduceRight skip holes
    const sum_l = arr.reduce(i32, 0, {}, struct {
        fn f(_: void, a: i32, v: i32, _: usize) i32 {
            return a + v;
        }
    }.f);
    const sum_r = arr.reduceRight(i32, 0, {}, struct {
        fn f(_: void, a: i32, v: i32, _: usize) i32 {
            return a + v;
        }
    }.f);
    try testing.expectEqual(@as(i32, 80), sum_l);
    try testing.expectEqual(@as(i32, 80), sum_r);

    // values / keys / entries visit up to length() treating holes as defaultElement()
    var small = try ZArray(i32).fromSlice(testing.allocator, &[_]i32{ 5, 6 });
    defer small.deinit();
    try small.deleteChecked(0);
    try small.setLength(4); // [<hole>, 6, <hole>, <hole>]

    var vit = small.values();
    try testing.expectEqual(@as(?i32, 0), vit.next());
    try testing.expectEqual(@as(?i32, 6), vit.next());
    try testing.expectEqual(@as(?i32, 0), vit.next());
    try testing.expectEqual(@as(?i32, 0), vit.next());
    try testing.expectEqual(@as(?i32, null), vit.next());

    var kit = small.keys();
    try testing.expectEqual(@as(?usize, 0), kit.next());
    try testing.expectEqual(@as(?usize, 1), kit.next());
    try testing.expectEqual(@as(?usize, 2), kit.next());
    try testing.expectEqual(@as(?usize, 3), kit.next());
    try testing.expectEqual(@as(?usize, null), kit.next());

    var eit = small.entries();
    const e0 = eit.next().?;
    try testing.expectEqual(@as(usize, 0), e0.index);
    try testing.expectEqual(@as(i32, 0), e0.value);
    const e1 = eit.next().?;
    try testing.expectEqual(@as(usize, 1), e1.index);
    try testing.expectEqual(@as(i32, 6), e1.value);
    const e2 = eit.next().?;
    try testing.expectEqual(@as(usize, 2), e2.index);
    try testing.expectEqual(@as(i32, 0), e2.value);
    const e3 = eit.next().?;
    try testing.expectEqual(@as(usize, 3), e3.index);
    try testing.expectEqual(@as(i32, 0), e3.value);
    try testing.expect(eit.next() == null);
}

test "fromOwnedSlice transfers ownership with zero copy and zero leaks" {
    const owned = try testing.allocator.alloc(i32, 4);
    owned[0] = 10;
    owned[1] = 20;
    owned[2] = 30;
    owned[3] = 40;
    const orig_ptr = owned.ptr;

    var arr = ZArray(i32).fromOwnedSlice(testing.allocator, owned);
    defer arr.deinit();

    // Pointer identity proves zero copy
    try testing.expectEqual(orig_ptr, arr.toSlice().ptr);
    try testing.expectEqual(@as(usize, 4), arr.length());
    try testing.expectEqual(@as(usize, 4), arr.capacity());

    // Mutating and growing afterwards works cleanly
    _ = try arr.push(50);
    try testing.expectEqual(@as(usize, 5), arr.length());
    try testing.expectEqual(@as(i32, 50), arr.get(4));
}

test "join and stringify with integers, floats, strings, optionals, holes, and structs" {
    // Integers including extremes (stack bufPrint path)
    var ints = try ZArray(i64).fromSlice(testing.allocator, &[_]i64{
        0,
        -1,
        42,
        std.math.minInt(i64),
        std.math.maxInt(i64),
    });
    defer ints.deinit();
    const s_ints = try ints.join(",", testing.allocator);
    defer testing.allocator.free(s_ints);
    try testing.expectEqualStrings("0,-1,42,-9223372036854775808,9223372036854775807", s_ints);

    // Floats: NaN, Infinity, -Infinity, -0.0
    var floats = try ZArray(f64).fromSlice(testing.allocator, &[_]f64{
        std.math.nan(f64),
        std.math.inf(f64),
        -std.math.inf(f64),
        -0.0,
        1.5,
    });
    defer floats.deinit();
    const s_floats = try floats.join(",", testing.allocator);
    defer testing.allocator.free(s_floats);
    try testing.expectEqualStrings("NaN,Infinity,-Infinity,0,1.5", s_floats);

    // Strings
    var strs = try ZArray([]const u8).fromSlice(testing.allocator, &[_][]const u8{ "a", "b", "c" });
    defer strs.deinit();
    const s_strs = try strs.join("-", testing.allocator);
    defer testing.allocator.free(s_strs);
    try testing.expectEqualStrings("a-b-c", s_strs);

    // Optionals (null renders as empty string)
    var opts = try ZArray(?i32).fromSlice(testing.allocator, &[_]?i32{ 1, null, 3 });
    defer opts.deinit();
    const s_opts = try opts.join(",", testing.allocator);
    defer testing.allocator.free(s_opts);
    try testing.expectEqualStrings("1,,3", s_opts);

    // Holey array join renders holes as empty string
    var holey = try ZArray(i32).fromSlice(testing.allocator, &[_]i32{ 1, 2, 3 });
    defer holey.deinit();
    try holey.deleteChecked(1);
    try holey.setLength(4);
    const s_holey = try holey.join(",", testing.allocator);
    defer testing.allocator.free(s_holey);
    try testing.expectEqualStrings("1,,3,", s_holey);

    // Fallback {any} direct print into list (no temporary allocPrint)
    const Pair = struct { a: i32, b: i32 };
    var pairs = try ZArray(Pair).fromSlice(testing.allocator, &[_]Pair{
        .{ .a = 1, .b = 2 },
        .{ .a = 3, .b = 4 },
    });
    defer pairs.deinit();
    const s_pairs = try pairs.join(";", testing.allocator);
    defer testing.allocator.free(s_pairs);
    try testing.expect(std.mem.indexOf(u8, s_pairs, "1") != null);
    try testing.expect(std.mem.indexOf(u8, s_pairs, "4") != null);
}
