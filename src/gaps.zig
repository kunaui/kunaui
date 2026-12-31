const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const workspace = @import("workspace.zig");
const W = workspace.Workspace;
const Category = @import("address_bar.zig").Category;
const v = @import("style.zig");

pub const page_size: u64 = 4096;
const address_limit = @as(u65, 1) << 64;

fn code(section: kuna.Item) bool {
    const start = section.address orelse return false;
    return section.size != 0 and section.size - 1 <= std.math.maxInt(u64) - start and Category.of(section) == .code;
}

// 线性视图尚未建立时，跳转和恢复历史也要遵守相同的节区边界。
pub fn span(w: *const W, addr: u64) ?u64 {
    const object = w.cached(.object) orelse return null;
    const index = &w.linear.gaps;
    if (!w.linear.dirty and index.object == object and w.linear.starts.len == w.functions().len + 1) {
        const gap = index.before("address", addr) orelse return null;
        const offset = addr - gap.address;
        return if (offset < gap.size) gap.size - offset else null;
    }
    var section: ?kuna.Item = null;
    for (object.object.?.sections) |item| {
        if (!code(item) or addr < item.address.? or addr - item.address.? >= item.size) continue;
        if (section) |prev| {
            if (item.address.? > prev.address.? or (item.address == prev.address and item.size >= prev.size)) continue;
        }
        section = item;
    }
    const region = section orelse return null;
    var remaining = region.size - (addr - region.address.?);
    for (w.functions()) |f| {
        if (f.address > addr) {
            remaining = @min(remaining, f.address - addr);
        } else if (addr - f.address < @max(1, f.size)) return null;
    }
    return remaining;
}

const Gap = struct {
    address: u64,
    size: u64,
    row: usize,

    fn pages(g: Gap) usize {
        return @intCast((g.size - 1) / page_size + 1);
    }
};

pub const Index = struct {
    object: ?*const kuna.Snapshot = null,
    ranges: std.ArrayList(Gap) = .empty,

    fn before(index: *const Index, comptime field: []const u8, value: u64) ?Gap {
        const ranges = index.ranges.items;
        var lo: usize = 0;
        var hi = ranges.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (@field(ranges[mid], field) <= value) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) null else ranges[lo - 1];
    }

    pub fn pageAt(index: *const Index, row: usize) ?Page {
        const gap = index.before("row", row) orelse return null;
        const number = row - gap.row;
        if (number >= gap.pages()) return null;
        const offset = number * page_size;
        return .{ .address = gap.address + offset, .size = @min(page_size, gap.size - offset), .gap = gap };
    }
};

// 节区和函数都按地址推进。游标只前进，嵌套函数和重叠节区都不会重复产生空隙。
pub const Sweep = struct {
    region: usize = 0,
    cursor: u65 = 0,
    row: usize = 0,

    pub fn begin(w: *W, object: ?*const kuna.Snapshot) Sweep {
        const index = &w.linear.gaps;
        index.object = object;
        index.ranges.clearRetainingCapacity();
        // 地址栏在缺少节区时会合成比例尺，不能据此判断可执行范围。
        if (object) |page| {
            for (page.object.?.sections) |item| if (code(item)) return .{};
        }
        return .{ .region = w.map.regions.items.len };
    }

    pub fn until(s: *Sweep, w: *W, next: ?kuna.Function) void {
        const limit: u65 = if (next) |f| f.address else address_limit;
        const regions = w.map.regions.items;
        while (s.region < regions.len) : (s.region += 1) {
            const r = regions[s.region];
            if (r.category != .code) continue;
            if (r.start >= limit) break;
            const end = @as(u65, r.start) + r.size;
            const start = @max(s.cursor, r.start);
            const stop = @min(end, limit);
            if (start < stop) {
                const gap: Gap = .{ .address = @intCast(start), .size = @intCast(stop - start), .row = s.row };
                w.linear.gaps.ranges.append(w.engine.gpa, gap) catch @panic("OOM");
                s.row += gap.pages();
                s.cursor = stop;
            }
            if (end > limit) break;
        }
        if (next) |f| s.cursor = @max(s.cursor, @as(u65, f.address) + @max(1, f.size));
    }
};

pub const Page = struct {
    address: u64,
    size: u64,
    gap: Gap,

    pub fn draw(p: Page, w: *const W, c: *ui.Context, height: f32, width: f32) ?workspace.Location {
        const available = !w.offline or w.pages.contains(.{ .kind = .hex, .address = p.address });
        const box = ui.div(c).row().w(width).h(height).px(12).gap(12).itemsCenter().bg(v.panel).hover(if (available) v.hover else v.panel).control();
        defer box.end();
        const range = c.print("0x{x} – 0x{x}", .{ p.address, p.address + (p.size - 1) });
        const label = if (available) "查看字节" else "离线 · 未缓存字节";
        c.addA11y(box.index, .button, label, range, false, available);
        v.text(c, "代码空隙", 12, v.gold);
        v.mono(c, range, 12, v.muted);
        v.mono(c, c.print("{d} B", .{p.size}), 11, v.faint);
        v.text(c, label, 12, if (available) v.accent else v.faint);
        const data = @import("data_listing.zig").gap(w, c, p.address, p.size);
        if (data.len != 0) v.mono(c, data, 12, v.purple);
        if (p.gap.size > page_size) {
            const number = (p.address - p.gap.address) / page_size + 1;
            v.mono(c, c.print("{d}/{d} · 0x{x} – 0x{x} · 共 {d} B", .{ number, p.gap.pages(), p.gap.address, p.gap.address + (p.gap.size - 1), p.gap.size }), 11, v.faint);
        }
        if (!available or !box.clicked()) return null;
        c.focusId(0);
        return .{ .kind = .hex, .address = p.address, .symbol = null, .data_only = true };
    }
};
