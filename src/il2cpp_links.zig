const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const meta = @import("il2cpp_metadata.zig");
const v = @import("style.zig");
const pressed = @import("commands.zig").pressed;
const A = std.mem.Allocator;
const C = ui.Context;

const Entry = struct { slots: ?[]const u64, used: bool = false };

// 映像内部按 MethodDef 编号关联，重载和共享实现不依赖名称。
pub fn bind(a: A, data: meta.Metadata, modules: []const kuna.CodeModule) !usize {
    for (data.classes) |class| for (class.methods) |*m| {
        m.address = null;
    };
    if (data.version < 24 or modules.len == 0) return 0;
    var names: std.StringHashMapUnmanaged(Entry) = .empty;
    defer names.deinit(a);
    for (modules) |module| {
        const entry = try names.getOrPut(a, module.name);
        entry.value_ptr.* = .{ .slots = if (entry.found_existing) null else module.methods };
    }
    for (data.images) |image| {
        const entry = names.getPtr(image.name) orelse continue;
        if (entry.used) entry.slots = null;
        entry.used = true;
    }
    var seen: std.ArrayList(bool) = .empty;
    defer seen.deinit(a);
    try seen.ensureTotalCapacity(a, data.methods.len);
    var linked: usize = 0;
    images: for (data.images) |image| {
        const entry = names.get(image.name) orelse continue;
        const slots = entry.slots orelse continue;
        const classes = data.classes[image.type_start..][0..image.type_count];
        var total: usize = 0;
        for (classes) |class| total += class.methods.len;
        if (total == 0 or slots.len != total) continue;
        try seen.resize(a, total);
        @memset(seen.items, false);
        for (classes) |class| for (class.methods) |m| {
            if (m.token <= 0x06000000 or m.token > 0x06000000 + total) continue :images;
            const i = m.token - 0x06000001;
            if (seen.items[i]) continue :images;
            seen.items[i] = true;
        };
        for (classes) |class| for (class.methods) |*m| {
            const address = slots[m.token - 0x06000001];
            if (address == 0) continue;
            m.address = address;
            linked += 1;
        };
    }
    return linked;
}

pub const State = struct {
    generation: usize = 0,
    linked: usize = 0,
    method: ?usize = null,
    field: ?usize = null,
    reveal: bool = false,
    locating: bool = false,
    message: []const u8 = "",

    pub fn sync(s: *State, w: *W, data: meta.Metadata) void {
        const page = w.cached(.object);
        const generation = if (page) |p| p.generation else 0;
        if (generation == s.generation) return;
        const modules = if (page) |p| p.object.?.il2cpp orelse &.{} else &.{};
        s.linked = bind(w.engine.gpa, data, modules) catch {
            s.message = "内存不足，无法关联方法";
            s.generation = generation;
            return;
        };
        s.generation = generation;
        s.message = "";
    }

    pub fn pending(w: *const W) bool {
        if (w.inventory == null) return w.loading == .functions or w.database != null;
        if (w.offline) return false;
        if (w.cached(.object)) |p| if (p.object.?.il2cpp != null and w.loading != .object) return false;
        return w.loading == .object or (!w.find_attempted.contains(.object) and w.loading != null);
    }

    pub fn status(s: *const State, w: *W, c: *C) []const u8 {
        if (s.message.len != 0) return s.message;
        if (pending(w)) return "正在关联";
        if (w.inventory == null) return "";
        if (s.linked != 0) return c.print("已关联 {d}", .{s.linked});
        if (w.cached(.object)) |p| if (p.object.?.il2cpp != null) return "无匹配方法";
        return if (w.offline) "离线 · 无索引" else "暂无索引";
    }

    pub fn select(s: *State, index: ?usize) void {
        s.method = index;
        s.field = null;
        s.locating = false;
        s.reveal = true;
        s.message = "";
    }

    pub fn move(s: *State, c: *C, class: meta.Class) bool {
        const i = s.method orelse return false;
        const next: ?usize = switch (c.input.key orelse return false) {
            .up => i -| 1,
            .down => @min(i + 1, class.methods.len - 1),
            .page_up => i -| 6,
            .page_down => @min(i + 6, class.methods.len - 1),
            .home => 0,
            .end => class.methods.len - 1,
            .left => null,
            else => return false,
        };
        s.select(next);
        c.input.key = null;
        c.changed = true;
        return true;
    }

    pub fn visit(s: *State, w: *W, c: *C, kind: kuna.Kind, address: u64) void {
        if (w.offline and !w.pages.contains(.{ .kind = kind, .address = address })) {
            s.message = "离线 · 目标未缓存";
            c.changed = true;
            return;
        }
        w.dismiss(c);
        // 原生槽指向入口，不能被相邻函数的估算长度吞掉。
        if (kind != .references) for (w.functions(), 0..) |f, i| {
            if (f.address == address) return w.navigate(.{ .address = address, .kind = kind, .symbol = i });
        };
        w.navigate(.{ .kind = kind, .address = address });
    }

    pub fn actions(s: *State, w: *W, c: *C, m: meta.Method, small: bool, shortcuts: bool) void {
        const address = m.address orelse return v.text(c, "该方法没有已确认的原生地址", 12, v.muted);
        const row = ui.div(c).row().wFull().itemsCenter().gap(4);
        defer row.end();
        const code = v.button(c, "", "反汇编", if (small) "" else "Enter", true);
        const pseudo = v.button(c, "", "伪代码", if (small) "" else w.keys.hint(.pseudo), false);
        const refs = v.button(c, "", "引用", if (small) "" else w.keys.hint(.refs), false);
        const copy = v.tool(c, "doc.on.doc", "复制原生地址", true);
        if (code or (shortcuts and c.input.key == .enter)) {
            c.input.key = null;
            return s.visit(w, c, .assembly, address);
        }
        if (pseudo or (shortcuts and pressed(c, w.keys.get(.pseudo)))) return s.visit(w, c, .pseudocode, address);
        if (refs or (shortcuts and pressed(c, w.keys.get(.refs)))) return s.visit(w, c, .references, address);
        if (copy or (shortcuts and pressed(c, w.keys.get(.copy)))) {
            c.clipboard.write(c.clipboard.ctx, c.print("0x{x}", .{address}));
            s.message = "已复制地址";
            c.changed = true;
        }
    }
};
