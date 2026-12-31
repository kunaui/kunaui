const std = @import("std");
const Instruction = @import("kuna.zig").Instruction;
const Allocator = std.mem.Allocator;

pub const Kind = enum { equal, changed, removed, added };

// 单侧增删行的另一侧记录插入位置，不解引用。
pub const Row = struct { left: u32, right: u32, kind: Kind };

pub const Result = struct {
    rows: std.ArrayList(Row) = .empty,
    counts: std.EnumArray(Kind, usize) = .initFill(0),
    approximate: bool = false,

    pub fn deinit(r: *Result, a: Allocator) void {
        r.rows.deinit(a);
        r.* = .{};
    }

    pub fn tenths(r: *const Result) usize {
        const equal = r.counts.get(.equal);
        const total = r.rows.items.len + equal + r.counts.get(.changed);
        // 向下取整，避免极少量差异显示为 100%。
        return if (total == 0) 0 else equal * 2000 / total;
    }

    pub fn swap(r: *Result) void {
        std.mem.swap(usize, r.counts.getPtr(.added), r.counts.getPtr(.removed));
        for (r.rows.items) |*row| {
            std.mem.swap(u32, &row.left, &row.right);
            row.kind = switch (row.kind) {
                .added => .removed,
                .removed => .added,
                else => row.kind,
            };
        }
    }
};

fn same(a: anytype, b: @TypeOf(a)) bool {
    if (@TypeOf(a) == Instruction) return std.mem.eql(u8, a.mnemonic, b.mnemonic) and std.mem.eql(u8, a.operands, b.operands);
    return std.mem.eql(u8, a, b);
}

const Builder = struct {
    result: Result = .{},
    left: usize = 0,
    right: usize = 0,

    fn emit(b: *Builder, kind: Kind) void {
        b.result.rows.appendAssumeCapacity(.{ .left = @intCast(b.left), .right = @intCast(b.right), .kind = kind });
        b.result.counts.getPtr(kind).* += 1;
        if (kind != .added) b.left += 1;
        if (kind != .removed) b.right += 1;
    }

    // 两个相同行之间先配对修改，多出的部分再标为新增或删除。
    fn gap(b: *Builder, left: usize, right: usize) void {
        while (b.left < left and b.right < right) b.emit(.changed);
        while (b.left < left) b.emit(.removed);
        while (b.right < right) b.emit(.added);
    }

    fn exact(b: *Builder, a: Allocator, lhs: anytype, rhs: @TypeOf(lhs)) !void {
        const width = rhs.len + 1;
        const table = try a.alloc(u16, (lhs.len + 1) * width);
        defer a.free(table);
        @memset(table[lhs.len * width ..], 0);
        var i = lhs.len;
        while (i > 0) {
            i -= 1;
            const row = table[i * width ..][0..width];
            const next = table[(i + 1) * width ..][0..width];
            row[rhs.len] = 0;
            var j = rhs.len;
            while (j > 0) {
                j -= 1;
                row[j] = if (same(lhs[i], rhs[j])) next[j + 1] + 1 else @max(next[j], row[j + 1]);
            }
        }
        const start = b.left;
        var j: usize = 0;
        while (i < lhs.len and j < rhs.len) {
            if (same(lhs[i], rhs[j])) {
                b.gap(start + i, start + j);
                b.emit(.equal);
                i += 1;
                j += 1;
            } else if (table[(i + 1) * width + j] >= table[i * width + j + 1]) {
                i += 1;
            } else j += 1;
        }
    }

    // 超过预算时仅向前查看固定条数，保持线性耗时。
    fn nearby(b: *Builder, lhs: anytype, rhs: @TypeOf(lhs)) void {
        b.result.approximate = true;
        while (b.left < lhs.len and b.right < rhs.len) {
            const i = b.left;
            const j = b.right;
            if (same(lhs[i], rhs[j])) {
                b.emit(.equal);
                continue;
            }
            for (1..17) |d| {
                if (i + d < lhs.len and same(lhs[i + d], rhs[j])) {
                    b.gap(i + d, j);
                    break;
                }
                if (j + d < rhs.len and same(lhs[i], rhs[j + d])) {
                    b.gap(i, j + d);
                    break;
                }
            } else b.emit(.changed);
        }
    }
};

fn bytes(items: anytype) usize {
    var n: usize = 0;
    for (items) |item| n += if (@TypeOf(item) == Instruction) item.mnemonic.len + item.operands.len else item.len;
    return n;
}

pub fn compare(a: Allocator, lhs: []const Instruction, rhs: []const Instruction) !Result {
    return alignRows(a, lhs, rhs);
}

pub fn compareLines(a: Allocator, lhs: []const []const u8, rhs: []const []const u8) !Result {
    return alignRows(a, lhs, rhs);
}

fn alignRows(a: Allocator, lhs: anytype, rhs: @TypeOf(lhs)) !Result {
    const n = @min(lhs.len, rhs.len);
    var prefix: usize = 0;
    while (prefix < n and same(lhs[prefix], rhs[prefix])) prefix += 1;
    var l = lhs.len;
    var r = rhs.len;
    while (l > prefix and r > prefix and same(lhs[l - 1], rhs[r - 1])) {
        l -= 1;
        r -= 1;
    }
    var b: Builder = .{};
    errdefer b.result.deinit(a);
    try b.result.rows.ensureTotalCapacityPrecise(a, lhs.len + r - prefix);
    while (b.left < prefix) b.emit(.equal);
    const x = lhs[prefix..l];
    const y = rhs[prefix..r];
    if (x.len != 0 and y.len != 0) {
        // 最长公共子序列表最多 1 MiB，另限制长行的比较量。
        if ((x.len + 1) *| (y.len + 1) <= 512 * 1024 and @min(bytes(x) *| y.len, bytes(y) *| x.len) <= 32 * 1024 * 1024) {
            try b.exact(a, x, y);
        } else b.nearby(lhs[0..l], rhs[0..r]);
    }
    b.gap(l, r);
    while (b.left < lhs.len) b.emit(.equal);
    return b.result;
}
