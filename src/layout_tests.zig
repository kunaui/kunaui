const std = @import("std");
const layout = @import("type_layout.zig");
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const Types = layout.Types;
const Abi = layout.Abi;

fn size(types: *const Types, kind: []const u8, name: []const u8, bytes: u64, alignment: u8) !void {
    const actual = types.resolve(kind, name) orelse return error.UnknownSize;
    try equal(bytes, actual.bytes);
    try equal(alignment, actual.alignment);
}

test "目标 ABI 决定指针和 long 宽度，未知平台不套用宿主机布局" {
    const elf = Types{ .abi = Abi.detect("Elf", "X86_64").? };
    const pe = Types{ .abi = Abi.detect("Pe", "X86_64").? };
    const arm = Types{ .abi = Abi.detect("Elf", "Arm").? };
    const mac = Types{ .abi = Abi.detect("MachO", "Aarch64").? };
    try size(&elf, "const unsigned long int", "value", 8, 8);
    try size(&pe, "long", "value", 4, 4);
    try size(&arm, "long", "value", 4, 4);
    try size(&mac, "long", "value", 8, 8);
    try size(&pe, "struct Node *const *", "links[3]", 24, 8);
    try size(&arm, "void*", "links[3]", 12, 4);
    try size(&pe, "uintptr_t", "address", 8, 8);
    try size(&arm, "size_t", "len", 4, 4);
    try size(&arm, "unsigned long long int", "wide", 8, 8);
    try expect(Abi.detect("Elf", "Unknown") == null);
    try expect(Abi.detect("Unknown", "X86_64") == null);
    try expect(Abi.detect("Pe", "Riscv64") == null);
}

test "32 位 x86 和 ARM 的八字节成员对齐及首尾填充" {
    for ([_][]const u8{ "I386", "Arm" }, [_]u8{ 4, 8 }) |arch, alignment| {
        const types = Types{ .abi = Abi.detect("Elf", arch).? };
        var l: layout.Layout = .{};
        try equal(0, l.add(&types, "char", "tag").?.offset);
        const wide = l.add(&types, "double", "value").?;
        try equal(alignment, wide.offset);
        try equal(alignment - 1, wide.padding);
        try equal(alignment + 8, l.add(&types, "uint8_t", "flags[3]").?.offset);
        const summary = l.finish(types.abi).?;
        try equal(alignment, summary.size.alignment);
        try equal(2 * alignment + 8, summary.size.bytes);
        try equal(alignment - 3, summary.tail);
        try equal(2 * alignment - 4, summary.padding);
    }
}

test "本地别名和嵌套结构体数组使用含尾部填充的步长" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const types = try Types.init(arena.allocator(), .lp64,
        \\typedef unsigned short Count;
        \\typedef Count Counts[3];
        \\struct Pair { uint32_t key; Count value; };
        \\typedef struct Pair Item;
        \\typedef struct { Item items[2]; Counts totals; } Group;
        \\struct Node { struct Node *next; Group group; bool enabled; };
        \\typedef struct Bad { Unknown value; } Bad;
    );
    try size(&types, "struct Pair", "pairs[3]", 24, 4);
    try size(&types, "const Item", "pair", 8, 4);
    try size(&types, "Counts", "batches[2]", 12, 2);
    try size(&types, "Group", "group", 24, 4);
    try size(&types, "struct Node", "node", 40, 8);
    try expect(types.resolve("Bad", "bad") == null);
    try expect(types.resolve("struct Bad", "bad") == null);
    try expect(types.resolve("Pair", "pair") == null);
}

test "未知类型后不推测偏移或结构体大小" {
    const types = Types{ .abi = .lp64 };
    var l: layout.Layout = .{};
    try expect(l.finish(types.abi) == null);
    _ = l.add(&types, "float", "position[3]").?;
    try expect(l.add(&types, "struct Missing", "next") == null);
    try expect(l.add(&types, "int", "count") == null);
    try equal(1, l.known);
    try equal(12, l.end);
    try expect(l.finish(types.abi) == null);
    for ([_][]const u8{ "void", "enum State", "long double", "unsigned Thing", "short long", "int *unknown" }) |kind| {
        try expect(types.resolve(kind, "field") == null);
    }
    for ([_][]const u8{ "values[]", "values[0]", "values[", "values[0x]", "flags:1" }) |name| {
        try expect(types.resolve("int", name) == null);
    }
}

test "数组乘法、成员起点和尾部填充不越过目标地址空间" {
    const types = Types{ .abi = .ilp32 };
    try expect(types.resolve("int", "array[1073741824]") == null);
    var l: layout.Layout = .{};
    _ = l.add(&types, "uint32_t", "tag").?;
    _ = l.add(&types, "char", "buffer[4294967291]").?;
    try expect(l.finish(types.abi) == null);
    try expect(l.add(&types, "int", "overflow") == null);
    try expect(l.add(&types, "char", "tail") == null);
    const wide = Types{ .abi = .lp64 };
    try expect(wide.resolve("uint64_t", "array[18446744073709551615]") == null);
}

test "字段偏移索引沿用目标对齐，区分内部字节、字段间填充及尾部" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]Abi{ .lp64, .llp64, .i386_sysv }, [_]u64{ 8, 4, 4 }) |abi, start| {
        const records = try layout.index(arena.allocator(), abi,
            \\typedef struct PairTag { int a; short b; } Pair;
            \\struct Frame { char tag; long code; Pair array[2]; char flag; };
        );
        const frame = records.getPtr("Frame").?;
        try equal(start, frame.slots.get("code").?.offset);
        try expect(frame.at(0).field.start == 0 and frame.at(start - 1) == .padding);
        const array = frame.at(start * 2 + 15).field;
        try std.testing.expectEqualStrings("array", array.name);
        try equal(start * 2, array.start);
        try std.testing.expectEqualStrings("flag", frame.at(start * 2 + 16).field.name);
        try expect(frame.at(start * 2 + 17) == .tail);
        try expect(frame.at(frame.total.?) == .outside);
        try expect(frame.at(std.math.maxInt(u64)) == .outside);
    }
}

test "字段偏移忽略重名、联合体和不确定的后续字段" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const records = try layout.index(arena.allocator(), .lp64,
        \\struct Mixed { int certain; Missing opaque; int uncertain; };
        \\struct Dup { int value; char value[2]; };
        \\struct Bad { int value; Missing opaque; int value; };
        \\struct Double { int a; };
        \\struct Double { int b; };
        \\union Choice { int i; char ch; };
        \\typedef struct { int count; char data[16]; } Header;
    );
    const mixed = records.getPtr("Mixed").?;
    try std.testing.expectEqualStrings("certain", mixed.at(3).field.name);
    try expect(mixed.at(4) == .unknown and mixed.slots.get("uncertain") == null);
    for ([_][]const u8{ "Dup", "Bad", "Double", "Choice" }) |name| {
        if (records.getPtr(name)) |r| try expect(r.at(0) == .unknown);
    }
    try std.testing.expectEqualStrings("data", records.getPtr("Header").?.at(19).field.name);
    try equal(16, layout.parseOffset(" 0X10 ").?);
    try equal(10, layout.parseOffset("010").?);
    for ([_][]const u8{ "", "0x", "0xx", "-1", "+1", "1_0", "0x10000000000000000" }) |bad| {
        try expect(layout.parseOffset(bad) == null);
    }
}
