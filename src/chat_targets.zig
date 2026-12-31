const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const C = ui.Context;
const v = @import("style.zig");
const clean = @import("chat_answer.zig").safeText;

pub const limit = 8;

// 只保存入口地址，函数列表重排不会改变本轮范围。
pub const Set = struct {
    entries: [limit]u64 = undefined,
    len: usize = 0,
    sites: ?[limit - 1]u64 = null,

    pub fn same(self: *const Set, other: *const Set) bool {
        if (!std.mem.eql(u64, self.addresses(), other.addresses())) return false;
        if (self.sites) |sites| return other.sites != null and std.mem.eql(u64, sites[0 .. self.len - 1], other.sites.?[0 .. self.len - 1]);
        return other.sites == null;
    }

    pub fn addresses(self: *const Set) []const u64 {
        return self.entries[0..self.len];
    }

    pub fn contains(self: *const Set, addr: u64) bool {
        return std.mem.findScalar(u64, self.addresses(), addr) != null;
    }

    pub fn add(self: *Set, addr: u64) !void {
        if (self.contains(addr)) return;
        if (self.len == limit) return error.TooManyTargets;
        self.sites = null;
        self.entries[self.len] = addr;
        self.len += 1;
    }

    pub fn remove(self: *Set, i: usize) void {
        self.sites = null;
        self.len -= 1;
        std.mem.copyForwards(u64, self.entries[i..self.len], self.entries[i + 1 .. self.len + 1]);
    }

    pub fn valid(self: *const Set, w: *W) bool {
        w.map.prepare(w);
        for (self.addresses()) |addr| {
            const f = w.map.function(w, addr) orelse return false;
            if (f.address != addr or w.map.imports.contains(addr)) return false;
        }
        return true;
    }

    pub fn question(self: *const Set, a: std.mem.Allocator, prompt: []const u8) ![]const u8 {
        if (self.len == 0) return prompt;
        var buf: [limit * 21]u8 = undefined;
        var used: usize = 0;
        for (self.addresses()) |addr| used += (try std.fmt.bufPrint(buf[used..], " 0x{x}", .{addr})).len;
        if (self.sites) |sites| {
            var path: std.ArrayList(u8) = .empty;
            errdefer path.deinit(a);
            try path.print(a, "{s}\n\n本轮函数入口（只读）:{s}\n已知调用链（调用点不是额外入口）", .{ prompt, buf[0..used] });
            for (sites[0 .. self.len - 1], 0..) |site, i| try path.print(a, "\n0x{x} @ 0x{x} → 0x{x}", .{ self.entries[i], site, self.entries[i + 1] });
            return path.toOwnedSlice(a);
        }
        return std.fmt.allocPrint(a, "{s}\n\n本轮函数入口（只读）:{s}", .{ prompt, buf[0..used] });
    }
};

pub const Editor = struct {
    visible: bool = false,
    staged: Set = .{},
    problem: ?[]const u8 = null,

    pub fn open(self: *Editor, w: *W, c: *C, selected: bool) void {
        const s = &w.chat;
        if (s.job != null or s.rewinding or s.archive.pending != null or s.confirm_rewind) return;
        if (!s.visible) s.toggle(c);
        s.archive.visible = false;
        s.queue.visible = false;
        s.write_owner = null;
        self.* = .{ .visible = true, .staged = s.targets };
        if (selected) self.merge(w);
        c.focusId(0);
    }

    pub fn merge(self: *Editor, w: *W) void {
        self.problem = null;
        var next = self.staged;
        for (w.multi.indices.keys()) |idx| {
            next.add(w.functions()[idx].address) catch {
                self.problem = "最多 8 个函数。请缩小选择后再加入。";
                return;
            };
        }
        if (!next.valid(w)) {
            self.problem = "选区包含导入项或已失效的函数，请重新选择。";
            return;
        }
        self.staged = next;
    }

    fn apply(self: *Editor, w: *W, c: *C) void {
        const s = &w.chat;
        if (!self.staged.valid(w)) {
            self.problem = "入口已变化，请移除失效的函数。";
            return;
        }
        if (self.staged.len > 0) {
            s.detach(w.engine.gpa);
            s.agent_mode = true;
        }
        s.targets = self.staged;
        s.problem = null;
        self.close(w, c);
    }

    fn close(self: *Editor, w: *W, c: *C) void {
        self.visible = false;
        if (!w.chat.settings) w.chat.draft.focus();
        c.changed = true;
    }

    pub fn view(self: *Editor, w: *W, c: *C) void {
        const body = ui.div(c).column().wFull().grow().p(12).gap(10).clip();
        defer body.end();
        const top = ui.div(c).row().wFull().itemsCenter();
        ui.text(c, "分析范围", .{ .size = 17, .weight = .semibold, .color = v.ink });
        v.space(c);
        v.mono(c, c.print("{d} / 8", .{self.staged.len}), 13, v.accent);
        top.end();
        info(c, if (self.staged.sites != null) "将按顺序发送函数入口和调用点。增删函数会改为普通分析范围。" else "发送入口地址，Agent 可按需读取这些函数的代码、变量和交叉引用。修改建议需逐项确认。", v.muted);
        const tools = ui.div(c).row().wFull().gap(5).itemsCenter();
        if (w.symbol()) |f| if (!self.staged.contains(f.address) and v.button(c, "plus", "加入当前", "", false)) {
            self.problem = null;
            self.staged.add(f.address) catch {
                self.problem = "最多 8 个函数。";
            };
        };
        if (w.multi.count() > 0 and v.button(c, "", c.print("加入所选 {d}", .{w.multi.count()}), "", false)) self.merge(w);
        v.space(c);
        if (self.staged.len > 0 and v.button(c, "", "移除全部", "", false)) {
            self.staged = .{};
            self.problem = null;
        }
        tools.end();
        if (self.problem) |msg| info(c, msg, v.gold);
        const list = ui.div(c).column().wFull().grow().gap(6).scrollY();
        if (self.staged.len == 0) info(c, "在函数列表中按 Ctrl 或 Shift 多选，再点击「加入所选」。", v.muted);
        w.map.prepare(w);
        for (self.staged.addresses(), 0..) |addr, i| {
            ui.keyInt(c, addr);
            const row = ui.div(c).row().wFull().h(58).px(10).itemsCenter().gap(6).rounded(9).bg(v.elevated);
            const label = ui.div(c).column().w(0).grow().gap(4).clip();
            const f = w.map.function(w, addr);
            const name = if (f != null and f.?.address == addr) w.book.label(addr, f.?.name) else "入口已失效";
            ui.text(c, clean(c, name) catch "无法显示名称", .{ .size = 14, .weight = .semibold, .color = v.ink, .truncate = .ellipsis });
            v.mono(c, c.print("0x{x}", .{addr}), 12, v.accent);
            label.end();
            const cached = w.pages.contains(.{ .kind = .pseudocode, .address = addr }) or w.pages.contains(.{ .kind = .assembly, .address = addr });
            v.text(c, if (cached) "已缓存" else if (w.offline) "离线缺页" else "按需读取", 12, if (cached) v.mint else v.muted);
            const remove = v.tool(c, "xmark", "移除函数", true);
            row.end();
            if (self.staged.sites) |sites| if (i + 1 < self.staged.len) {
                v.mono(c, c.print("  ↓  调用点 0x{x}", .{sites[i]}), 12, v.gold);
            };
            if (remove) {
                self.staged.remove(i);
                self.problem = null;
                c.changed = true;
                break;
            }
        }
        list.end();
        if (w.chat.context != null and self.staged.len != 0) info(c, "确认后会替换当前代码附件。", v.gold);
        const foot = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer foot.end();
        if (v.button(c, "", "取消", "", false)) self.close(w, c);
        v.space(c);
        if (v.button(c, "", if (self.staged.len == 0) "使用当前函数" else "确认范围", "", true)) self.apply(w, c);
    }
};

fn info(c: *C, text: []const u8, color: ui.Color) void {
    ui.text(c, text, .{ .size = 13, .line_height = 20, .color = color, .wrap = true });
}
