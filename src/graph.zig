const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const v = @import("style.zig");
const flow = @import("graph_layout.zig");
const assembly = @import("assembly.zig");
const Workspace = @import("workspace.zig").Workspace;
const variables = @import("variables.zig");
const Highlight = variables.Highlight;
const C = ui.Context;
const Point = ui.Point;
const Rect = ui.Rect;
const clamp = std.math.clamp;
const controls = @import("graph_controls.zig");
const history = @import("block_history.zig");
const color = controls.color;
const detail = controls.detail;

fn num(n: usize) f32 {
    return @floatFromInt(n);
}

fn pt(x: f32, y: f32) Point {
    return .{ .x = x, .y = y };
}

const Hit = struct { block: usize, row: ?usize };

pub const Focus = struct {
    block: usize,
    row: usize,

    pub fn find(blocks: []const kuna.Block, address: u64) ?Focus {
        for (blocks, 0..) |block, i| {
            if (block.start > address or block.instructions.len == 0) continue;
            if (block.instructions[block.instructions.len - 1].address < address) continue;
            for (block.instructions, 0..) |ins, j| {
                if (ins.address == address) return .{ .block = i, .row = j };
            }
        }
        return null;
    }
};

const Camera = struct {
    size: ui.Size = .{},
    offset: Point = .{},
    scale: f32 = 1,

    fn project(self: Camera, p: Point) Point {
        return pt(p.x * self.scale + self.offset.x, p.y * self.scale + self.offset.y);
    }

    fn rect(self: Camera, r: Rect) Rect {
        return .{ .x = self.offset.x + r.x * self.scale, .y = self.offset.y + r.y * self.scale, .w = r.w * self.scale, .h = r.h * self.scale };
    }

    fn visible(self: Camera, r: Rect) bool {
        return r.x + r.w >= -8 and r.y + r.h >= -8 and r.x <= self.size.w + 8 and r.y <= self.size.h + 8;
    }

    fn center(self: Camera) Point {
        return pt(self.size.w / 2, self.size.h / 2);
    }

    fn fitScale(self: Camera, size: ui.Size) f32 {
        return @min(@max(1, self.size.w - 48) / size.w, @max(1, self.size.h - 48) / size.h);
    }

    fn fit(self: *Camera, size: ui.Size) void {
        self.scale = @min(1, self.fitScale(size));
        self.offset = pt((self.size.w - size.w * self.scale) / 2, (self.size.h - size.h * self.scale) / 2);
    }

    fn locate(self: *Camera, graph: flow.Layout, focus: ?Focus) void {
        const here = focus orelse Focus{ .block = 0, .row = 0 };
        const box = graph.nodes[here.block].rect;
        const z = self.scale;
        const x = @max(22, (self.size.w - box.w * z) / 2);
        const y = if (box.h * z <= self.size.h - 44)
            (self.size.h - box.h * z) / 2
        else
            @min(22, self.size.h / 2 - (flow.body_y + (num(here.row) + 0.5) * flow.row_h) * z);
        self.offset = pt(x - box.x * z, y - box.y * z);
    }

    // 保持光标下的指令位置不变。
    fn zoom(self: *Camera, anchor: Point, factor: f32, size: ui.Size) void {
        const z = clamp(self.scale * factor, @min(0.18, self.fitScale(size)), 2.5);
        const ratio = z / self.scale;
        self.offset = pt(anchor.x + (self.offset.x - anchor.x) * ratio, anchor.y + (self.offset.y - anchor.y) * ratio);
        self.scale = z;
    }

    fn constrain(self: *Camera, size: ui.Size) void {
        const w = size.w * self.scale;
        const h = size.h * self.scale;
        const dx = @min(60, self.size.w / 2, w / 2);
        const dy = @min(flow.title_h * self.scale / 2, self.size.h / 2, h / 2);
        self.offset.x = clamp(self.offset.x, dx - w, self.size.w - dx);
        self.offset.y = clamp(self.offset.y, dy - h, self.size.h - dy);
    }
};

const Drag = struct { start: Point, offset: Point, moved: bool = false };

pub const State = struct {
    storage: ?std.heap.ArenaAllocator = null,
    graph: flow.Layout = undefined,
    source: usize = 0,
    count: usize = 0,
    camera: Camera = .{},
    drag: ?Drag = null,
    selected: ?u64 = null,
    focus: ?Focus = null,
    overview: bool = true,

    pub fn deinit(self: *State) void {
        if (self.storage) |arena| arena.deinit();
        self.* = .{};
    }

    pub fn reset(self: *State) void {
        self.deinit();
    }

    fn toggle(self: *State, i: usize) void {
        self.graph.setFolded(i, i + 1, !self.graph.nodes[i].folded());
    }

    /// 快捷键沿用上一帧的选中块。
    pub fn toggleSelected(self: *State) void {
        const focus = self.focus orelse return;
        self.toggle(focus.block);
        const r = self.camera.rect(self.graph.nodes[focus.block].rect);
        if (!self.camera.visible(r)) self.camera.locate(self.graph, focus);
    }

    /// 历史中的同一落点也要重新居中并展开。
    pub fn locateSelection(self: *State) void {
        self.selected = null;
        self.drag = null;
        if (self.camera.scale < detail) self.camera.scale = 1;
    }

    fn reveal(self: *State) void {
        const focus = self.focus orelse return;
        if (self.graph.nodes[focus.block].folded()) {
            self.toggle(focus.block);
            if (self.camera.scale < detail) self.camera.scale = 1;
        }
    }

    fn foldAll(self: *State, folded: bool) void {
        const cam = &self.camera;
        const graph = &self.graph;
        // 优先固定当前块，已移出视口时固定视口中间层。
        const middle = (cam.size.h / 2 - cam.offset.y) / cam.scale;
        var rank = @min(graph.firstVisible(middle), graph.layers.len - 1);
        if (self.focus) |focus| {
            const node = graph.nodes[focus.block];
            if (cam.visible(cam.rect(node.rect))) rank = node.rank;
        }
        const y = graph.layers[rank].y;
        graph.setFolded(0, self.count, folded);
        cam.offset.y += (y - graph.layers[rank].y) * cam.scale;
    }

    fn prepare(self: *State, c: *C, blocks: []const kuna.Block) !void {
        if (self.source == @intFromPtr(blocks.ptr) and self.count == blocks.len) return;
        self.reset();
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        errdefer arena.deinit();
        const cell = @max(9, c.text.width("0", .{ .mono = true, .size = 13 }) + 1);
        self.graph = try flow.build(arena.allocator(), c.alloc(), blocks, cell);
        self.storage = arena;
        self.source = @intFromPtr(blocks.ptr);
        self.count = blocks.len;
    }

    pub fn view(self: *State, c: *C, blocks: []const kuna.Block, w: *@import("workspace.zig").Workspace) ?u64 {
        return self.render(c, blocks, w, null);
    }

    pub fn render(self: *State, c: *C, blocks: []const kuna.Block, w: *Workspace, peer: ?u64) ?u64 {
        const highlight = if (peer == null) Highlight.init(w.cached(.pseudocode), variables.Cursor.capture(w)) else Highlight{};
        return self.renderWithHighlight(c, blocks, w, peer, highlight);
    }

    pub fn renderWithHighlight(self: *State, c: *C, blocks: []const kuna.Block, w: *Workspace, peer: ?u64, highlight: Highlight) ?u64 {
        ui.key(c, "cfg");
        const root = ui.div(c).column().wFull().grow().clip().bg(v.bg);
        defer root.end();
        if (blocks.len == 0) {
            self.reset();
            message(c, "没有可显示的基本块");
            return null;
        }
        self.prepare(c, blocks) catch {
            message(c, "内存不足，无法布局控制流图");
            return null;
        };
        const camera = &self.camera;
        const prev = camera.*;
        const track = peer == null and w.current.kind == .graph and blocks.len > 1;
        const action = controls.toolbar(c, prev.size, prev.scale, blocks.len, self.overview, w, track);
        const selected = peer orelse w.selected_address;
        v.rule(c);
        const area = ui.div(c).wFull().grow().clip().wheel().control();
        defer area.end();
        const hit = area.interaction();
        const cv = ui.canvas(c, .{ .width = .fill, .height = .fill });
        const bounds = hit.rect orelse return null;
        if (bounds.w <= 0 or bounds.h <= 0) return null;
        camera.size = .{ .w = bounds.w, .h = bounds.h };
        const changed = self.selected != selected;
        if (changed) {
            self.selected = selected;
            self.focus = Focus.find(blocks, selected);
            if (track) {
                if (self.focus) |focus| history.record(w, blocks[focus.block].start, selected);
            }
            self.reveal();
        }
        const resized = prev.size.w != bounds.w or prev.size.h != bounds.h;
        if (prev.size.w == 0 or (resized and (prev.size.w < 480) != (bounds.w < 480))) {
            // 跨窄屏布局时重新定位，保证入口和当前行可见。
            if (camera.fitScale(self.graph.size) >= (if (bounds.w < 480) @as(f32, detail) else 0.88)) {
                camera.fit(self.graph.size);
            } else {
                camera.scale = 1;
                camera.locate(self.graph, self.focus);
                if (self.focus == null or self.focus.?.block == 0) camera.offset.y = @min(24, camera.offset.y);
            }
        } else if (changed and self.focus != null) {
            camera.locate(self.graph, self.focus);
        } else {
            camera.offset.x += (bounds.w - prev.size.w) / 2;
            camera.offset.y += (bounds.h - prev.size.h) / 2;
        }
        switch (action) {
            .none => {},
            .overview => self.overview = !self.overview,
            .smaller => camera.zoom(camera.center(), 1.0 / 1.2, self.graph.size),
            .larger => camera.zoom(camera.center(), 1.2, self.graph.size),
            .fit => camera.fit(self.graph.size),
            .fold_all, .expand_all => self.foldAll(action == .fold_all),
            .restore, .locate => {
                self.reveal();
                if (action == .restore or camera.scale < detail) camera.scale = 1;
                camera.locate(self.graph, self.focus);
            },
        }
        const mouse = pt(c.input.mouse.x - bounds.x, c.input.mouse.y - bounds.y);
        const click = self.gesture(c, hit, mouse);
        camera.constrain(self.graph.size);
        // 布局尺寸来自上一帧，等分屏与工具栏高度稳定后再命中指令。
        if (resized or prev.scale != camera.scale) {
            c.changed = true;
            c.frameIn(0);
        }

        const pointed = if (hit.hovered) self.pick(blocks, mouse) else null;
        var result: ?u64 = null;
        if (click and peer == null) w.operand = null;
        if (pointed) |target| {
            if (target.row) |row| {
                const node = self.graph.nodes[target.block];
                const base = camera.rect(node.rect);
                const top = base.y + (flow.body_y + num(row) * flow.row_h) * camera.scale;
                const visible = camera.scale >= detail and !node.folded() and mouse.y >= top and mouse.y < top + flow.row_h * camera.scale;
                const secondary = peer == null and visible and @import("context_menu.zig").open(w, c, area, .graph, row);
                if (click or secondary) {
                    const ins = blocks[target.block].instructions[row];
                    const x = mouse.x - base.x - (flow.pad_x + node.address_w + node.mnemonic_w) * camera.scale;
                    if (peer == null) assembly.pick(w, c, ins, .{ .size = 13 * camera.scale, .mono = true }, if (visible) x else -1);
                    self.selected = ins.address;
                    self.focus = .{ .block = target.block, .row = row };
                    if (track) history.record(w, blocks[target.block].start, ins.address);
                    result = ins.address;
                    if (hit.double_clicked or camera.scale < detail) {
                        self.reveal();
                        camera.scale = 1;
                        camera.locate(self.graph, self.focus);
                    }
                }
            } else if (click) self.toggle(target.block);
        }
        if (click or result != null) c.changed = true;
        if (peer == null and w.operand != null and self.focus != null and self.graph.nodes[self.focus.?.block].folded()) w.operand = null;
        const branch = self.draw(c, cv, blocks, if (self.drag != null and self.drag.?.moved) null else pointed, w, highlight, peer == null);
        if (self.overview and blocks.len > 1 and bounds.w >= 520 and bounds.h >= 300) self.minimap(c);
        if (branch) |target| {
            if (peer != null) return target;
            c.focusId(0);
            var loc = w.current;
            loc.focus = target;
            loc.byte = null;
            w.navigate(loc);
            return null;
        }
        return result;
    }

    fn minimap(self: *State, c: *C) void {
        const cam = &self.camera;
        const size = self.graph.size;
        const width: f32 = 156;
        const height: f32 = 112;
        const z = @min((width - 20) / size.w, (height - 20) / size.h);
        const origin = pt((width - size.w * z) / 2, (height - size.h * z) / 2);
        const mini: Camera = .{ .scale = z, .offset = origin };
        const map = ui.div(c).absolute().offset(cam.size.w - width - 14, cam.size.h - height - 14).size(width, height).bg(v.panel).border(v.border).rounded(8).clip().occlude().control();
        defer map.end();
        const hit = map.interaction();
        const cv = ui.canvas(c, .{ .width = .fill, .height = .fill });
        if (hit.pressed or hit.clicked) {
            const r = hit.rect orelse return;
            cam.offset = pt(cam.size.w / 2 - (c.input.mouse.x - r.x - origin.x) / z * cam.scale, cam.size.h / 2 - (c.input.mouse.y - r.y - origin.y) / z * cam.scale);
            cam.constrain(size);
            c.changed = true;
        }
        // 超大图按像素抽样，当前块始终显示。
        if (self.graph.links.len <= 500) for (self.graph.links) |link| {
            var points: [6]Point = undefined;
            for (&points, link.points) |*p, src| p.* = mini.project(src);
            cv.polyline(&points, .{ .width = 1, .color = color(link.kind) });
        };
        const stride = 1 + self.graph.nodes.len / 1000;
        var i: usize = 0;
        while (i < self.graph.nodes.len) : (i += stride) {
            var r = mini.rect(self.graph.nodes[i].rect);
            r.h = @max(1, r.h);
            r.w = @max(1, r.w);
            cv.rect(r, v.faint.alpha(0.65), 1);
        }
        if (self.focus) |focus| {
            var r = mini.rect(self.graph.nodes[focus.block].rect);
            r.h = @max(2, r.h);
            r.w = @max(2, r.w);
            cv.rect(r, v.accent, 1);
        }
        const x = clamp(origin.x - cam.offset.x / cam.scale * z, 3, width - 4);
        const y = clamp(origin.y - cam.offset.y / cam.scale * z, 3, height - 4);
        const right = clamp(origin.x + (cam.size.w - cam.offset.x) / cam.scale * z, x + 1, width - 3);
        const bottom = clamp(origin.y + (cam.size.h - cam.offset.y) / cam.scale * z, y + 1, height - 3);
        cv.rect(.{ .x = x, .y = y, .w = right - x, .h = bottom - y }, v.blue.alpha(0.13), 1);
        cv.polyline(&.{ pt(x, y), pt(right, y), pt(right, bottom), pt(x, bottom), pt(x, y) }, .{ .width = 1.2, .color = v.blue });
    }

    fn gesture(self: *State, c: *C, hit: ui.Interaction, mouse: Point) bool {
        const input = &c.input;
        const camera = &self.camera;
        if (input.pointer_cancelled or !input.window_active) {
            self.drag = null;
            return false;
        }
        if (hit.hovered) {
            const wheel = input.scroll;
            if (input.ctrl or input.cmd) {
                if (wheel.y != 0) camera.zoom(mouse, @exp2(clamp(wheel.y * 0.006, -1, 1)), self.graph.size);
            } else if (input.shift and wheel.x == 0) {
                camera.offset.x += wheel.y;
            } else {
                camera.offset.x += wheel.x;
                camera.offset.y += wheel.y;
            }
            if (input.zoom != 1) camera.zoom(mouse, input.zoom, self.graph.size);
            camera.offset.x += input.pan.x;
            camera.offset.y += input.pan.y;
        }
        if (hit.pressed and input.pressed) self.drag = .{ .start = mouse, .offset = camera.offset };
        if (self.drag) |*drag| {
            const dx = mouse.x - drag.start.x;
            const dy = mouse.y - drag.start.y;
            if (dx * dx + dy * dy >= 16) drag.moved = true;
            const moved = drag.moved;
            if (moved and (hit.pressed or input.released)) camera.offset = pt(drag.offset.x + dx, drag.offset.y + dy);
            if (!hit.pressed) self.drag = null;
            if (moved) return false;
        }
        return hit.clicked;
    }

    fn pick(self: *const State, blocks: []const kuna.Block, mouse: Point) ?Hit {
        const camera = self.camera;
        const p = pt((mouse.x - camera.offset.x) / camera.scale, (mouse.y - camera.offset.y) / camera.scale);
        const idx = self.graph.firstVisible(p.y);
        if (idx == self.graph.layers.len) return null;
        const layer = self.graph.layers[idx];
        if (p.y < layer.y) return null;
        for (self.graph.order[layer.first..][0..layer.count]) |i| {
            const r = self.graph.nodes[i].rect;
            if (r.x > p.x) break;
            if (i >= blocks.len or !r.contains(p)) continue;
            if (camera.scale >= detail and p.y < r.y + flow.title_h) return .{ .block = i, .row = null };
            if (blocks[i].instructions.len == 0) continue;
            if (self.graph.nodes[i].folded()) {
                const current = self.focus != null and self.focus.?.block == i;
                return .{ .block = i, .row = if (current) self.focus.?.row else 0 };
            }
            const row: usize = @intFromFloat(@max(0, p.y - r.y - flow.body_y) / flow.row_h);
            return .{ .block = i, .row = @min(row, blocks[i].instructions.len - 1) };
        }
        return null;
    }

    fn draw(self: *const State, c: *C, cv: *ui.Canvas, blocks: []const kuna.Block, pointed: ?Hit, w: *const Workspace, highlight: Highlight, primary: bool) ?u64 {
        var jump: ?u64 = null;
        const camera = self.camera;
        const graph = self.graph;
        const focus = self.focus;
        for (graph.links, 0..) |*link, i| {
            if (!camera.visible(camera.rect(link.bounds))) continue;
            const active = if (focus) |f| link.from == f.block or link.to == f.block else false;
            connector(cv, camera, link, active);
            if (camera.scale < detail or link.kind == .jump or link.to >= blocks.len) continue;
            const edges = blocks[link.from].successors;
            if (edges.len != 2) continue;
            const taken: usize = if (std.mem.eql(u8, edges[0].kind, "branch")) 0 else 1;
            if (!std.mem.eql(u8, edges[taken].kind, "branch") or !std.mem.eql(u8, edges[1 - taken].kind, "fallthrough")) continue;
            const target = blocks[link.to].start;
            if (branchLabel(c, camera, link, i, target)) jump = target;
        }
        const first = graph.firstVisible(-camera.offset.y / camera.scale);
        for (graph.layers[first..]) |layer| {
            if (layer.y * camera.scale + camera.offset.y > camera.size.h) break;
            for (graph.order[layer.first..][0..layer.count]) |idx| {
                const node = graph.nodes[idx];
                const r = camera.rect(node.rect);
                if (r.x > camera.size.w) break;
                if (!camera.visible(r)) continue;
                if (idx >= blocks.len) {
                    endpoint(c, cv, node, r, camera.scale);
                    continue;
                }
                const active = if (focus) |f| f.block == idx else false;
                const hot = if (pointed) |f| f.block == idx else false;
                drawBlock(c, cv, camera, node, blocks[idx], idx == 0, if (active) focus.?.row else null, if (hot) pointed else null, w, highlight, primary);
            }
        }
        return jump;
    }
};

// 标签沿出口排列，避免覆盖箭头或缩放后的指令。
fn branchLabel(c: *C, camera: Camera, link: *const flow.Link, index: usize, target: u64) bool {
    const p = camera.project(link.points[0]);
    const z = camera.scale;
    const r = Rect{ .x = p.x + 3 * z, .y = p.y + z, .w = 45 * z, .h = 21 * z };
    if (!camera.visible(r)) return false;
    const label = if (link.kind == .taken) "真分支" else "假分支";
    const hint = c.print("跳转到 0x{x}", .{target});
    ui.key(c, c.print("branch-{d}", .{index}));
    const button = ui.div(c).absolute().offset(r.x, r.y).size(r.w, r.h).rounded(4 * z).center().hover(v.hover).control().tooltip(hint, .{});
    defer button.end();
    c.addA11y(button.index, .button, label, hint, false, true);
    v.text(c, label, 11.5 * z, color(link.kind));
    return button.clicked();
}

fn message(c: *C, text: []const u8) void {
    const center = ui.div(c).sizeFull().center();
    defer center.end();
    v.text(c, text, 14, v.muted);
}

fn connector(cv: *ui.Canvas, camera: Camera, link: *const flow.Link, active: bool) void {
    const tint = color(link.kind).alpha(if (active) 1 else 0.66);
    const z = camera.scale;
    const width = clamp(z * (if (active) @as(f32, 2.4) else 1.8), 0.7, 4);
    const tip = camera.project(link.points[5]);
    const h = clamp(9 * z, 1, 19);
    // 先画整条线的衬底，避免后一段擦掉转角。
    var points: [6]Point = undefined;
    var n: usize = 0;
    for (link.points, 0..) |p, i| {
        var b = camera.project(p);
        if (i == 5) b.y -= h * 0.6;
        if (n > 0 and std.meta.eql(points[n - 1], b)) continue;
        points[n] = b;
        n += 1;
    }
    cv.polyline(points[0..n], .{ .width = width + 3, .color = v.bg });
    cv.polyline(points[0..n], .{ .width = width, .color = tint });
    cv.triangle(tip, pt(tip.x - h * 0.54, tip.y - h), pt(tip.x + h * 0.54, tip.y - h), tint, 7);
}

fn inset(r: Rect, d: f32) Rect {
    return .{ .x = r.x + d, .y = r.y + d, .w = @max(0, r.w - 2 * d), .h = @max(0, r.h - 2 * d) };
}

fn endpoint(c: *C, cv: *ui.Canvas, node: flow.Node, r: Rect, z: f32) void {
    cv.rect(r, color(node.kind).alpha(0.7), r.h / 2);
    cv.rect(inset(r, z), v.panel, r.h / 2);
    if (z < detail) return;
    const row = ui.div(c).absolute().offset(r.x, r.y).size(r.w, r.h).row().center().gap(8 * z);
    defer row.end();
    if (node.target) |target| {
        v.text(c, "图外", 12 * z, v.muted);
        v.mono(c, c.print("0x{x}", .{target}), 13 * z, color(node.kind));
    } else v.text(c, "间接跳转", 12 * z, v.muted);
}

fn drawBlock(c: *C, cv: *ui.Canvas, camera: Camera, node: flow.Node, block: kuna.Block, entry: bool, selected: ?usize, pointed: ?Hit, w: *const Workspace, highlight: Highlight, primary: bool) void {
    const z = camera.scale;
    const r = camera.rect(node.rect);
    const active = selected != null;
    const hover = if (pointed) |p| p.row else null;
    const hot = pointed != null and hover == null;
    const border = if (active) v.accent else if (pointed != null) v.faint else v.border.mix(v.faint, 0.30);
    const head = if (active) v.selected else if (hot) v.hover else v.elevated;
    const stroke = if (active) @max(1.5, z * 1.6) else @max(0.8, z);
    if (z < 0.14) {
        cv.rect(r, border, z * 4);
        return;
    }
    const inner = inset(r, stroke);
    const top = r.y + flow.title_h * z;
    cv.rect(r, border, 5 * z);
    if (z >= detail and top > 0) controls.header(c, r, z, block, entry, node.folded(), selected, hot, w);
    if (node.folded()) {
        cv.rect(inner, head, 4 * z);
        return;
    }
    cv.rect(inner, v.panel, 4 * z);
    cv.rect(.{ .x = inner.x, .y = inner.y, .w = inner.w, .h = top - inner.y }, head, 4 * z);
    cv.rect(.{ .x = inner.x, .y = top - 5 * z, .w = inner.w, .h = 5 * z }, head, 0);
    cv.rect(.{ .x = inner.x, .y = top, .w = inner.w, .h = z }, v.border, 0);
    const base = r.y + flow.body_y * z;
    const h = flow.row_h * z;
    // 长基本块只提交视口内的文字。
    const start: usize = @intFromFloat(@max(0, -base / h));
    if (start >= block.instructions.len) return;
    for (block.instructions[start..], start..) |ins, i| {
        const y = base + num(i) * h;
        if (y > camera.size.h) break;
        const occurrence = highlight.occurrence(ins.address);
        const related = !occurrence and selected != i and highlight.related(ins.address);
        if (selected == i or hover == i or occurrence or related) {
            const bg = if (selected == i) v.selected else if (hover == i) v.hover else if (occurrence) v.gold.alpha(0.10) else v.elevated;
            cv.rect(.{ .x = inner.x, .y = y, .w = inner.w, .h = h }, bg, 0);
            if (selected == i or occurrence or related) {
                cv.rect(.{ .x = inner.x, .y = y, .w = 3 * z, .h = h }, if (selected == i) v.accent else if (occurrence) v.gold else v.blue, 0);
            }
        }
        const x = r.x + flow.pad_x * z;
        if (z < detail) {
            cv.rect(.{ .x = x, .y = y + h * 0.4, .w = num(ins.mnemonic.len) * 7 * z, .h = h * 0.2 }, v.blue.alpha(0.65), z);
            cv.rect(.{ .x = x + node.mnemonic_w * z, .y = y + h * 0.4, .w = num(ins.operands.len) * 7 * z, .h = h * 0.2 }, v.faint.alpha(0.5), z);
            continue;
        }
        const note = w.book.at(ins.address);
        if (note.marked or note.comment.len != 0) cv.circle(pt(x - 6 * z, y + h / 2), 3 * z, if (note.marked) v.gold else v.blue);
        const line = ui.div(c).absolute().offset(x, y).row().size(r.w - 2 * flow.pad_x * z, h).itemsCenter();
        defer line.end();
        const address = ui.div(c).w(node.address_w * z).hFull().row().itemsCenter();
        if (note.local() and block.start != ins.address) {
            _ = address.clip();
            ui.text(c, note.alias, .{ .size = 11.5 * z, .color = v.gold, .mono = true, .truncate = .ellipsis });
        } else ui.textf(c, .{ .size = 11.5 * z, .color = if (occurrence) v.gold else if (selected == i) v.accent else if (related) v.blue else v.faint, .mono = true }, "{x:0>8}", .{ins.address});
        address.end();
        const opcode = ui.div(c).w(node.mnemonic_w * z).hFull().row().itemsCenter();
        v.mono(c, ins.mnemonic, 13 * z, assembly.opcode(ins.mnemonic));
        opcode.end();
        if (primary) assembly.draw(w, c, ins, .{ .size = 13 * z, .mono = true, .color = v.ink }, null) else assembly.operands(c, ins.operands, 13 * z, "");
    }
}
