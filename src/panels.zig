const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;
const dock = ui.dock;
const Kind = kuna.Kind;

pub const kinds = [_]Kind{ .assembly, .pseudocode, .hex };
pub const catalog = [_]dock.PanelInfo{
    .{ .title = "反汇编", .min_w = 240, .min_h = 120 },
    .{ .title = "伪代码", .min_w = 230, .min_h = 120 },
    .{ .title = "十六进制", .min_w = 230, .min_h = 132 },
};

pub fn id(kind: Kind) ?u8 {
    return switch (kind) {
        .assembly => 0,
        .pseudocode => 1,
        .hex => 2,
        else => null,
    };
}

fn initial() dock.Tree {
    var t = dock.Tree.init(&catalog);
    t.metrics = .{ .divider = 6, .header_height = 34, .bottom_inset = 0 };
    if (!t.insert(0, null) or !t.split(2, 0, .bottom) or !t.split(1, 0, .right)) unreachable;
    if (!t.setWeights(2, &.{ 0.65, 0.35 }, 0) or !t.setWeights(0, &.{ 0.51, 0.49 }, 0)) unreachable;
    return t;
}

// 只序列化有效节点，不保存指针与拖动状态。
const Node = struct {
    mode: enum { tabs, row, column },
    ids: []const u16,
    active: u8 = 0,
    weights: []const f32 = &.{},
};

pub const Saved = struct {
    enabled: bool,
    linked: bool = true,
    root: u8,
    nodes: []const Node,
    byte: ?u64,

    pub fn restore(s: Saved) !Panels {
        if (s.nodes.len == 0 or s.nodes.len > 5) return error.InvalidDatabase;
        var panels: Panels = .{ .enabled = s.enabled, .linked = s.linked, .byte = s.byte };
        const t = &panels.tree;
        t.node_count = @intCast(s.nodes.len);
        t.root = s.root;
        for (s.nodes, 0..) |record, i| {
            const n = record.ids.len;
            if (n == 0 or n > 3) return error.InvalidDatabase;
            var ids: [3]u8 = undefined;
            for (record.ids, 0..) |value, j| {
                if (value >= (if (record.mode == .tabs) kinds.len else s.nodes.len)) return error.InvalidDatabase;
                ids[j] = @intCast(value);
            }
            if (record.mode == .tabs) {
                var group = dock.Node.group(null);
                group.active_tab = record.active;
                group.tab_count = @intCast(n);
                @memcpy(group.tabs[0..n], ids[0..n]);
                t.nodes[i] = group;
            } else {
                if (record.weights.len != n) return error.InvalidDatabase;
                t.nodes[i] = dock.Node.split(if (record.mode == .row) .row else .column, ids[0..n], record.weights);
            }
        }
        if (!t.validate() or t.panelCount() != kinds.len) return error.InvalidDatabase;
        return panels;
    }
};

pub const Panels = struct {
    tree: dock.Tree = initial(),
    state: dock.State = .{},
    enabled: bool = false,
    linked: bool = true,
    scroll: @import("sync_scroll.zig").State = .{},
    wide: bool = false,
    variables_shown: bool = false,
    failed: std.EnumArray(Kind, bool) = .initFill(false),
    byte: ?u64 = null,
    last_hex: ?u64 = null,
    last_code: ?u64 = null,
    code_line: ?usize = null,
    assembly_height: f32 = 0,
    source_height: f32 = 0,

    pub fn save(self: *const Panels, a: std.mem.Allocator) !Saved {
        const t = &self.tree;
        const nodes = try a.alloc(Node, t.node_count);
        for (t.nodes[0..t.node_count], nodes) |node, *out| {
            const group = node.kind == .group;
            const source = if (group) node.tabs[0..node.tab_count] else node.children[0..node.child_count];
            const ids = try a.alloc(u16, source.len);
            for (source, ids) |value, *dest| dest.* = value;
            out.* = .{
                .mode = if (group) .tabs else if (node.axis == .row) .row else .column,
                .ids = ids,
                .active = node.active_tab,
                .weights = if (group) &.{} else try a.dupe(f32, node.weights[0..node.child_count]),
            };
        }
        return .{ .enabled = self.enabled, .linked = self.linked, .root = t.root, .nodes = nodes, .byte = self.byte };
    }

    pub fn split(self: *const Panels, loc: @import("workspace.zig").Location) bool {
        return self.enabled and self.wide and !loc.data_only and id(loc.kind) != null;
    }

    pub fn visit(self: *Panels, kind: Kind) void {
        self.scroll = .{};
        self.last_hex = null;
        self.last_code = null;
        self.code_line = null;
        self.failed = .initFill(false);
        if (id(kind)) |p| self.tree.focus(p);
    }

    /// 只切换滚动联动，保留当前选择和两侧视口。
    pub fn toggleLink(self: *Panels, w: *W) void {
        self.linked = !self.linked;
        w.saved = false;
    }

    pub fn toggle(self: *Panels, w: anytype) void {
        if (!self.wide or w.inventory == null) return;
        self.enabled = !self.split(w.current);
        if (w.current.data_only) {
            w.current.data_only = false;
            w.history[w.cursor].data_only = false;
        }
        self.state = .{};
        const line = if (w.current.kind == .pseudocode) self.code_line else null;
        self.visit(w.current.kind);
        self.code_line = line;
        w.reveal_instruction = true;
        w.saved = false;
        if (self.enabled and id(w.current.kind) == null) return w.switchTo(.assembly);
        if (!self.enabled and w.loading != null and w.loading != .functions and w.loading != w.current.kind) w.cancel();
        w.load();
    }

    pub fn shown(self: *const Panels) u8 {
        var mask: u8 = 0;
        for (0..kinds.len) |i| {
            if (self.tree.isShown(@intCast(i))) mask |= @as(u8, 1) << @intCast(i);
        }
        return mask;
    }

    pub fn next(self: *const Panels, w: anytype) ?Kind {
        const active = w.current.kind;
        if (!w.offline and !self.failed.get(.strings) and (active == .strings or (active == .references and w.page() == null))) {
            if (w.cached(.strings)) |page| {
                const native = page.native_strings orelse page.strings;
                if (native.len > 0 and native[0].xrefs == null and (active == .strings or @import("strings.zig").lookup(page, w.current.address) != null)) return .strings;
            }
        }
        if (w.page() == null and !self.failed.get(active)) return active;
        if (!w.offline and !self.failed.get(.pseudocode) and (active == .pseudocode or (self.split(w.current) and self.tree.isShown(id(.pseudocode).?)))) {
            if (w.originalPage(.pseudocode)) |p| if (p.request.edits.len == 0) {
                var expected: ?u64 = null;
                _ = w.types.declarations(w).prepared(p.request.address, &.{}, &expected);
                if (expected != p.managed_stamp) return .pseudocode;
            };
        }
        if (self.split(w.current)) {
            for (kinds, 0..) |kind, i| {
                if (self.tree.isShown(@intCast(i)) and !self.failed.get(kind) and w.cached(kind) == null) return kind;
            }
        }
        if (self.variables_shown and w.layouts.variables.visible and !w.offline and !self.failed.get(.pseudocode) and w.cached(.pseudocode) == null and @import("variables.zig").eligible(w)) return .pseudocode;
        if (@import("tab_sync.zig").missing(w)) |kind| return kind;
        if (@import("virtual_call.zig").needsAssembly(w)) return .assembly;
        if (w.layouts.adrl and !w.offline and !self.failed.get(.strings) and w.cached(.strings) == null) {
            if (w.cached(.assembly)) |p| if (p.adrl.pairs.len > 0) return .strings;
        }
        return null;
    }

    // 在绘制任一窗格前同步，隐藏的窗格保留待滚动行。
    pub fn syncCode(self: *Panels, w: anytype) void {
        const page = w.cached(.pseudocode) orelse return;
        if (self.last_code == w.selected_address) return;
        if (self.last_code != null or self.code_line == null or w.current.kind != .pseudocode) {
            if (w.current.kind != .pseudocode) {
                const cursor = @import("variables.zig").Cursor.resolve(page, w.selected_address);
                w.source = .{ .token = cursor.token, .ambiguous = cursor.ambiguous };
                self.code_line = cursor.line;
            } else {
                w.source = .{};
                self.code_line = page.sourceLine(w.selected_address);
            }
        }
        self.last_code = w.selected_address;
        w.source.reveal = self.code_line;
    }

    pub fn pick(self: *Panels, w: anytype, kind: Kind, addr: u64) void {
        if (kind != .pseudocode) {
            w.source = .{};
            self.last_code = null;
            self.code_line = null;
        }
        if (kind != .hex) w.hex_selection.clear();
        self.byte = if (kind == .hex) addr else null;
        w.selected_address = addr;
        if (kind == .hex) {
            if (w.cached(.assembly)) |p| {
                if (p.instructionAt(addr)) |i| w.selected_address = p.instructions[i].address;
            }
        }
        w.reveal_instruction = kind != .assembly;
        if (self.split(w.current)) {
            w.current.kind = kind;
            w.history[w.cursor].kind = kind;
            self.tree.focus(id(kind).?);
        }
    }
};
