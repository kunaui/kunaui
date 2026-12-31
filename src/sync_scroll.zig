const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;

const Pane = struct {
    id: u64,
    top: f32,

    fn moved(self: Pane, c: *const ui.Context) ?f32 {
        // 窗格变高时，布局自动收紧的范围不算用户滚动。
        const limit = ui.scrollMax(c, self.id);
        const top = @min(limit, ui.scrollOffset(c, self.id, .y));
        return if (top == @min(limit, self.top)) null else top;
    }
};

pub const State = struct {
    assembly: ?Pane = null,
    pseudocode: ?Pane = null,

    /// 在绘制任一窗格之前读取两侧滚动量，不依赖停靠顺序。
    pub fn begin(self: *State, w: *const W, c: *ui.Context) void {
        defer self.* = .{};
        if (!w.panels.linked or w.reveal_instruction or w.source.reveal != null) return;
        const dis = self.assembly orelse return;
        const src = self.pseudocode orelse return;
        const asm_top = dis.moved(c);
        const code_top = src.moved(c);
        const from_asm = asm_top != null;
        if (from_asm == (code_top != null)) return;
        const from = if (from_asm) dis else src;
        const to = if (from_asm) src else dis;
        const top = asm_top orelse code_top.?;
        const viewport = c.rects.get(from.id) orelse return;
        const target = c.rects.get(to.id) orelse return;
        const assembly = w.cached(.assembly) orelse return;
        const code = w.cached(.pseudocode) orelse return;
        if (code.links.len == 0) return;

        // 只用视口内首个明确映射，保留行在视口中的位置和行内偏移。
        const pairs = @import("adrl.zig").index(w, assembly);
        const base = w.linear.origin;
        const count = if (from_asm) base + assembly.instructions.len - pairs.pairs.len else code.folds.count;
        const row_height = w.fonts.active.height(if (from_asm) .assembly else .pseudocode);
        const target_height = w.fonts.active.height(if (from_asm) .pseudocode else .assembly);
        var row: usize = @intFromFloat(top / row_height);
        if (from_asm) row = @max(row, base);
        while (row < count) : (row += 1) {
            const y = @as(f32, @floatFromInt(row)) * row_height - top;
            if (y >= viewport.h) break;
            const dest = if (from_asm)
                code.folds.visual(code.sourceLine(assembly.instructions[pairs.original(row - base)].address) orelse continue)
            else
                base + pairs.visual(fromSource(assembly, code, code.folds.original(row)) orelse continue);
            const dy = @min(if (y < 0) y * target_height / row_height else y, @max(0, target.h - target_height));
            ui.setScrollOffset(c, to.id, .y, @as(f32, @floatFromInt(dest)) * target_height - dy);
            break;
        }
    }

    /// 列表处理完定位和边界后再记录，避免下一帧反向回滚。
    pub fn remember(self: *State, c: *const ui.Context, kind: kuna.Kind, id: u64) void {
        const pane: Pane = .{ .id = id, .top = ui.scrollOffset(c, id, .y) };
        switch (kind) {
            .assembly => self.assembly = pane,
            .pseudocode => self.pseudocode = pane,
            else => unreachable,
        }
    }
};

fn fromSource(assembly: *const kuna.Snapshot, code: *const kuna.Snapshot, i: usize) ?usize {
    const hidden = code.folds.hidden(i);
    if (hidden == 0) return instruction(assembly, code.sourceAddresses(i));
    for (code.mappingsIn(i, i + hidden)) |mapping| {
        if (instruction(assembly, mapping.addresses)) |row| return row;
    }
    return null;
}

fn instruction(assembly: *const kuna.Snapshot, addresses: []const u64) ?usize {
    for (addresses) |addr| {
        const row = assembly.instructionAt(addr) orelse continue;
        if (assembly.instructions[row].address == addr) return row;
    }
    return null;
}
