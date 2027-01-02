const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;
const Location = @import("workspace.zig").Location;
const adrl = @import("adrl.zig");
const Node = @import("tab_layout.zig").Node;

pub fn code(loc: Location) bool {
    return !loc.data_only and switch (loc.kind) {
        .assembly, .pseudocode, .hex, .graph => true,
        else => false,
    };
}

fn activeLink(w: *const W) ?u8 {
    const tree = &w.tabs.tree;
    if (tree.count == 1 or !w.panels.linked or !code(w.current)) return null;
    const link = tree.nodes[tree.group(w.tabs.active)].link;
    return if (link == 0) null else link;
}

pub fn waiting(w: *const W, index: usize) bool {
    const link = activeLink(w) orelse return false;
    const tree = &w.tabs.tree;
    const loc = w.tabs.location(w, index);
    return tree.nodes[tree.group(index)].link == link and code(loc) and loc.address == w.current.address and !w.panels.failed.get(loc.kind);
}

// 变量列表跳转时优先复用当前组的伪代码，保留汇编和控制流图。
pub fn sourcePeer(w: *const W) ?usize {
    const link = activeLink(w) orelse return null;
    for (w.tabs.tree.nodes[0..w.tabs.tree.count]) |n| {
        if (n.mask == 0 or n.link != link or n.front == w.tabs.active) continue;
        const loc = w.tabs.location(w, n.front);
        if (loc.kind == .pseudocode and loc.address == w.current.address) return n.front;
    }
    return null;
}

// 只跟随可见的代码页，不改隐藏标签和全局浏览器。
pub fn missing(w: *const W) ?kuna.Kind {
    if (w.offline) return null;
    const link = activeLink(w) orelse return null;
    for (w.tabs.tree.nodes[0..w.tabs.tree.count]) |n| {
        if (n.mask == 0 or n.link != link or n.front == w.tabs.active) continue;
        const dest = w.tabs.location(w, n.front);
        if (code(dest) and !w.panels.failed.get(dest.kind) and w.cached(dest.kind) == null) return dest.kind;
    }
    return null;
}

pub fn sync(w: *W, c: *ui.Context) void {
    if (w.database != null or w.loading == .functions or w.dialog == .pane_links) return;
    const link = activeLink(w) orelse return;
    w.panels.syncCode(w);
    const cursor = @import("variables.zig").Cursor.capture(w);
    const tabs = &w.tabs;
    for (tabs.tree.nodes[0..tabs.tree.count]) |n| {
        if (n.mask == 0 or n.link != link or n.front == tabs.active) continue;
        const tab = &tabs.entries[n.front];
        const dest = &tab.history[tab.cursor];
        if (!code(dest.*)) continue;
        const focus = w.selected_address;
        const byte = w.panels.byte;
        const preview = &tabs.previews[n.front];
        const moved = dest.address != w.current.address or (dest.focus orelse dest.address) != focus or dest.byte != byte;
        // 同一指令可能对应多个变量；仅标记变化时保留两侧视口。
        if (!moved and std.meta.eql(preview.cursor, cursor)) continue;
        if (dest.address != w.current.address) preview.diagram.reset();
        dest.* = .{ .kind = dest.kind, .symbol = w.current.symbol, .address = w.current.address, .focus = focus, .byte = byte };
        tab.source_line = if (dest.kind == .pseudocode) cursor.line else null;
        if (moved or (dest.kind == .pseudocode and preview.cursor.line != cursor.line)) {
            preview.reveal = true;
            preview.viewport = null;
        }
        preview.cursor = cursor;
        c.changed = true;
    }
}

pub const Viewport = struct {
    id: u64,
    owner: u64,
    kind: kuna.Kind,
    primary: bool,
    pitch: f32,
    columns: usize,
    origin: usize = 0,
    top: f32,

    // 非活动组也能滚动，按本组函数取映射。
    fn page(self: Viewport, w: *const W, kind: kuna.Kind) ?*kuna.Snapshot {
        const raw = w.pages.get(.{ .kind = kind, .address = self.owner }) orelse return null;
        return @import("patch_view.zig").page(w, raw);
    }

    fn address(self: Viewport, w: *const W, row: usize) ?u64 {
        const p = self.page(w, self.kind) orelse return null;
        switch (self.kind) {
            .assembly => {
                if (row < self.origin) return null;
                const i = adrl.index(w, p).original(row - self.origin);
                return if (i < p.instructions.len) p.instructions[i].address else null;
            },
            .pseudocode => {
                if (row >= (if (self.primary) p.folds.count else p.lines.len)) return null;
                const line = if (self.primary) p.folds.original(row) else row;
                const addresses = p.sourceAddresses(line);
                if (self.page(w, .assembly)) |dis| {
                    for (addresses) |addr| {
                        const i = dis.instructionAt(addr) orelse continue;
                        if (dis.instructions[i].address == addr) return addr;
                    }
                    return null;
                }
                return if (addresses.len > 0) addresses[0] else null;
            },
            .hex => return if (row * self.columns < p.count()) p.start + row * self.columns else null,
            else => return null,
        }
    }

    fn lineFor(self: Viewport, w: *const W, address_value: u64) ?usize {
        const p = self.page(w, self.kind) orelse return null;
        switch (self.kind) {
            .assembly => return self.origin + adrl.index(w, p).visual(p.instructionAt(address_value) orelse return null),
            .pseudocode => {
                const addr = if (self.page(w, .assembly)) |dis| if (dis.instructionAt(address_value)) |i| dis.instructions[i].address else address_value else address_value;
                const line = p.sourceLine(addr) orelse return null;
                return if (self.primary) p.folds.visual(line) else line;
            },
            .hex => return if (address_value >= p.start and address_value - p.start < p.count()) @intCast((address_value - p.start) / self.columns) else null,
            else => return null,
        }
    }
};

pub fn remember(w: *W, c: *ui.Context, index: usize, kind: kuna.Kind, id: u64, pitch: f32, columns: usize) void {
    if (!w.panels.linked or w.tabs.tree.count == 1) return;
    const loc = w.tabs.location(w, index);
    if (kind != loc.kind or !code(loc)) return;
    const primary = index == w.tabs.active;
    w.tabs.previews[index].viewport = .{ .id = id, .owner = loc.address, .kind = kind, .primary = primary, .pitch = pitch, .columns = columns, .origin = if (primary and kind == .assembly) w.linear.origin else 0, .top = ui.scrollOffset(c, id, .y) };
}

fn viewport(w: *const W, n: Node) ?Viewport {
    if (n.mask == 0 or n.link == 0) return null;
    const previous = w.tabs.previews[n.front].viewport orelse return null;
    const loc = w.tabs.location(w, n.front);
    if (previous.primary != (n.front == w.tabs.active) or previous.owner != loc.address or previous.kind != loc.kind or !code(loc)) return null;
    return previous;
}

// 用上帧实际滚动量定位，不改变选中地址，也不把程序定位回传给来源。
pub fn begin(w: *W, c: *ui.Context) void {
    sync(w, c);
    const tabs = &w.tabs;
    defer tabs.clearViewports();
    if (!w.panels.linked or w.database != null or w.loading == .functions) return;
    if (!w.busy() and missing(w) != null) w.load();
    const revealing = w.reveal_instruction and w.current.kind == .assembly or w.source.reveal != null and w.current.kind == .pseudocode;
    const active = if (revealing) activeLink(w) else null;
    const nodes = tabs.tree.nodes[0..tabs.tree.count];
    for (nodes) |n| {
        const src = viewport(w, n) orelse continue;
        if (n.link == active) continue;
        const top = ui.scrollOffset(c, src.id, .y);
        if (top == @min(ui.scrollMax(c, src.id), src.top)) continue;
        const r = c.rects.get(src.id) orelse continue;
        for (nodes) |peer| {
            if (peer.link != n.link) continue;
            const dst = viewport(w, peer) orelse continue;
            if (dst.id == src.id or dst.owner != src.owner) continue;
            const other = c.rects.get(dst.id) orelse continue;
            var row: usize = @intFromFloat(@max(0, top) / src.pitch);
            while (true) : (row += 1) {
                const y = @as(f32, @floatFromInt(row)) * src.pitch - top;
                if (y >= r.h) break;
                const addr = src.address(w, row) orelse continue;
                const target = dst.lineFor(w, addr) orelse continue;
                const dy = @min(y * dst.pitch / src.pitch, @max(0, other.h - dst.pitch));
                ui.setScrollOffset(c, dst.id, .y, @as(f32, @floatFromInt(target)) * dst.pitch - dy);
                break;
            }
        }
        break;
    }
}
