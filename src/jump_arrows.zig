const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const assembly = @import("assembly.zig");
const v = @import("style.zig");

const Link = struct {
    from: u32,
    to: u32,
    lane: u8 = 0,
    furthest: u32 = 0,

    fn start(edge: Link) u32 {
        return @min(edge.from, edge.to);
    }

    fn end(edge: Link) u32 {
        return @max(edge.from, edge.to);
    }

    fn before(_: void, a: Link, b: Link) bool {
        if (a.start() != b.start()) return a.start() < b.start();
        return a.end() < b.end();
    }
};

pub fn gutterWidth(lanes: usize, compact: bool) f32 {
    if (lanes == 0) return 0;
    const stride: f32 = if (compact) 4 else 6;
    return 14 + stride * @as(f32, @floatFromInt(lanes));
}

pub const Arrows = struct {
    edges: []const Link = &.{},
    lanes: usize = 0,

    // 每份反汇编构建一次，只连接当前列表内已解码的指令。
    pub fn build(page: *kuna.Snapshot) !Arrows {
        var links: std.ArrayList(Link) = .empty;
        for (page.instructions, 0..) |ins, i| {
            const addr = assembly.jumpDestination(ins) orelse continue;
            const j = page.instructionAt(addr) orelse continue;
            if (page.instructions[j].address != addr) continue;
            try links.append(page.arena.allocator(), .{ .from = @intCast(i), .to = @intCast(j) });
        }
        std.mem.sortUnstable(Link, links.items, {}, Link.before);
        var free: [5]u32 = @splat(0);
        var furthest: u32 = 0;
        var lanes: usize = 0;
        for (links.items) |*link| {
            const lane = for (free, 0..) |at, i| {
                if (at <= link.start()) break i;
            } else std.mem.findMin(u32, &free);
            free[lane] = @max(free[lane], link.end() + 1);
            lanes = @max(lanes, lane + 1);
            link.lane = @intCast(lane);
            furthest = @max(furthest, link.end());
            link.furthest = furthest;
        }
        return .{ .edges = links.items, .lanes = lanes };
    }

    pub fn visible(a: Arrows, first: usize, last: usize) Arrows {
        var lo: usize = 0;
        var hi = a.edges.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (a.edges[mid].furthest < first) lo = mid + 1 else hi = mid;
        }
        var end = lo;
        while (end < a.edges.len and a.edges[end].start() < last) end += 1;
        return .{ .edges = a.edges[lo..end], .lanes = a.lanes };
    }

    pub fn row(a: Arrows, c: *ui.Context, index: usize, selected: usize, compact: bool, height: f32) void {
        if (a.lanes == 0) return;
        const stride: f32 = if (compact) 4 else 6;
        const width = gutterWidth(a.lanes, compact);
        const mid = height / 2;
        const cv = ui.canvas(c, .{ .width = .{ .px = width }, .height = .{ .px = height } });
        for (a.edges) |edge| {
            if (index < edge.start() or index > edge.end()) continue;
            const active = selected == edge.from or selected == edge.to;
            const ink = if (edge.from >= edge.to) v.gold else v.blue;
            const color = if (active) ink else ink.alpha(0.56);
            const x = width - 9 - @as(f32, @floatFromInt(edge.lane + 1)) * stride;
            const top: f32 = if (index == edge.start()) (if (edge.from == edge.to) mid - 6 else mid) else 0;
            const bottom: f32 = if (index == edge.end()) (if (edge.from == edge.to) mid + 6 else mid) else height;
            const thickness: f32 = if (active) 2 else 1.25;
            cv.line(.{ .x = x, .y = top }, .{ .x = x, .y = bottom }, .{ .width = thickness, .color = color });
            if (index == edge.from) {
                const y = if (edge.from == edge.to) mid - 6 else mid;
                cv.line(.{ .x = x, .y = y }, .{ .x = width - 3, .y = y }, .{ .width = thickness, .color = color });
                cv.circle(.{ .x = width - 3, .y = y }, 2, color);
            }
            if (index == edge.to) {
                const y = if (edge.from == edge.to) mid + 6 else mid;
                cv.line(.{ .x = x, .y = y }, .{ .x = width - 6, .y = y }, .{ .width = thickness, .color = color });
                cv.triangle(.{ .x = width, .y = y }, .{ .x = width - 7, .y = y - 4 }, .{ .x = width - 7, .y = y + 4 }, color, 0);
            }
        }
    }
};
