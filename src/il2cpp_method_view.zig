const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const diff = @import("instruction_diff.zig");
const meta_diff = @import("il2cpp_diff.zig");
const W = @import("workspace.zig").Workspace;
const C = ui.Context;
const v = @import("style.zig");
const A = std.mem.Allocator;

pub const State = struct {
    pair: ?meta_diff.MethodPair = null,
    paths: [2][]const u8 = .{ "", "" },
    engines: [2]?*kuna.Engine = .{ null, null },
    pages: [2]?*kuna.Snapshot = .{ null, null },
    mode: Mode = .assembly,
    compact: bool = false,
    result: diff.Result = .{},
    prepared: bool = false,
    problem: ?[]const u8 = null,

    const Mode = enum { assembly, pseudocode };

    pub fn deinit(s: *State, a: A) void {
        for (&s.engines) |*slot| if (slot.*) |engine| {
            engine.cancel();
            a.destroy(engine);
            slot.* = null;
        };
        for (&s.pages) |*slot| if (slot.*) |page| {
            page.destroy();
            slot.* = null;
        };
        s.result.deinit(a);
        s.* = .{};
    }

    pub fn open(s: *State, w: *W, pair: meta_diff.MethodPair, current: []const u8, other: []const u8) void {
        s.deinit(w.engine.gpa);
        s.pair = pair;
        s.paths = .{ current, other };
        s.start(w);
    }

    pub fn start(s: *State, w: *W) void {
        s.cancel(w.engine.gpa);
        s.problem = null;
        s.prepared = false;
        for (0..2) |side| {
            const address = if (side == 0) s.pair.?.left_address else s.pair.?.right_address;
            if (address == null or s.paths[side].len == 0) {
                s.problem = if (side == 0) "当前版本没有可读取的原生地址。" else "对比版本没有可读取的原生地址。";
                continue;
            }
            const engine = w.engine.gpa.create(kuna.Engine) catch {
                s.problem = "内存不足，无法开始方法比较。";
                return;
            };
            engine.* = .{ .gpa = w.engine.gpa, .io = w.engine.io };
            s.engines[side] = engine;
            const kind: kuna.Kind = if (s.mode == .assembly) .assembly else .pseudocode;
            engine.start(.{ .kind = kind, .path = s.paths[side], .address = address.? }, .{}) catch {
                s.problem = "无法启动方法代码读取。";
                engine.cancel();
                w.engine.gpa.destroy(engine);
                s.engines[side] = null;
            };
        }
    }

    fn cancel(s: *State, a: A) void {
        for (&s.engines) |*slot| if (slot.*) |engine| {
            engine.cancel();
            a.destroy(engine);
            slot.* = null;
        };
        for (&s.pages) |*slot| if (slot.*) |page| {
            page.destroy();
            slot.* = null;
        };
    }

    fn poll(s: *State, a: A) bool {
        var changed = false;
        for (s.engines, 0..) |engine, side| if (engine) |e| {
            if (e.take()) |page| {
                if (page.problem != null) {
                    s.problem = if (side == 0) "当前版本无法读取此方法代码。" else "对比版本无法读取此方法代码。";
                    page.destroy();
                } else {
                    s.pages[side] = page;
                }
                a.destroy(e);
                s.engines[side] = null;
                changed = true;
            }
        };
        return changed;
    }

    fn prepare(s: *State, a: A) void {
        if (s.prepared or s.pages[0] == null or s.pages[1] == null) return;
        s.result.deinit(a);
        s.result = if (s.mode == .assembly)
            diff.compare(a, s.pages[0].?.instructions, s.pages[1].?.instructions) catch {
                s.problem = "内存不足，无法对齐方法指令。";
                return;
            }
        else blk: {
            const left = s.pages[0].?.lines;
            const right = s.pages[1].?.lines;
            break :blk diff.compareLines(a, left, right) catch {
                s.problem = "内存不足，无法对齐伪代码。";
                return;
            };
        };
        s.prepared = true;
    }

    fn text(s: *const State, side: usize, row: diff.Row, c: *C) []const u8 {
        if (s.mode == .pseudocode) {
            const page = s.pages[side].?;
            const index = if (side == 0) row.left else row.right;
            if ((side == 0 and row.kind == .added) or (side == 1 and row.kind == .removed)) return "";
            return if (index < page.lines.len) page.lines[index] else "";
        }
        const page = s.pages[side].?;
        const index = if (side == 0) row.left else row.right;
        if ((side == 0 and row.kind == .added) or (side == 1 and row.kind == .removed)) return "";
        if (index >= page.instructions.len) return "";
        const ins = page.instructions[index];
        return c.print("0x{x}  {s} {s}", .{ ins.address, ins.mnemonic, ins.operands });
    }

    fn header(s: *State, w: *W, c: *C) bool {
        const bar = ui.div(c).row().wFull().itemsCenter().gap(6);
        defer bar.end();
        if (v.button(c, "chevron.left", "返回报告", "", false)) {
            s.deinit(w.engine.gpa);
            return true;
        }
        v.text(c, s.pair.?.title, 14, v.ink);
        v.space(c);
        if (v.segment(c, "反汇编", s.mode == .assembly)) {
            s.mode = .assembly;
            s.start(w);
        }
        if (v.segment(c, "伪代码", s.mode == .pseudocode)) {
            s.mode = .pseudocode;
            s.start(w);
        }
        return false;
    }

    pub fn stop(s: *State, w: *W) void {
        s.cancel(w.engine.gpa);
        s.problem = "已取消读取，可重新开始。";
    }

    pub fn sync(s: *State, w: *W, c: *C) void {
        if (s.poll(w.engine.gpa)) s.prepare(w.engine.gpa);
        if (s.engines[0] != null or s.engines[1] != null) c.frameIn(0.05);
    }

    fn loading(s: *State, w: *W, c: *C) bool {
        const busy: usize = @as(usize, @intFromBool(s.engines[0] != null)) + @as(usize, @intFromBool(s.engines[1] != null));
        if (busy != 0) {
            v.text(c, c.print("正在读取两版方法代码 · {d}/2", .{2 - busy}), 13, v.accent);
            if (v.button(c, "xmark", "取消读取", "", false)) {
                s.stop(w);
                return true;
            }
        }
        if (s.pages[0] == null and s.pair.?.left_address == null) v.text(c, "当前版本没有可用地址", 12, v.gold);
        if (s.pages[1] == null and s.pair.?.right_address == null) v.text(c, "对比版本没有可用地址", 12, v.gold);
        return false;
    }

    pub fn view(s: *State, w: *W, c: *C) void {
        if (s.pair == null) return;
        if (s.header(w, c)) return;
        if (s.engines[0] != null or s.engines[1] != null) c.frameIn(0.05);
        if (loading(s, w, c)) return;
        if (s.problem) |problem| {
            const row = ui.div(c).row().wFull().itemsCenter().gap(8);
            v.text(c, problem, 13, v.red);
            if (v.button(c, "arrow.clockwise", "重新读取", "", false)) s.start(w);
            row.end();
            return;
        }
        if (!s.prepared) return;
        const counts = s.result.counts;
        const summary = ui.div(c).row().wFull().itemsCenter().gap(8);
        v.text(c, c.print("相同 {d} · 修改 {d} · 删除 {d} · 新增 {d}", .{ counts.get(.equal), counts.get(.changed), counts.get(.removed), counts.get(.added) }), 12, v.muted);
        v.space(c);
        if (v.button(c, "doc.on.doc", "复制差异", "", false)) {
            var out: std.Io.Writer.Allocating = .init(c.alloc());
            for (s.result.rows.items) |row| out.writer.print("{s}\t{d}\t{d}\n", .{ @tagName(row.kind), row.left, row.right }) catch @panic("OOM");
            c.clipboard.write(c.clipboard.ctx, out.written());
        }
        summary.end();
        const compact = c.size.w < 680;
        const resized = compact != s.compact;
        s.compact = compact;
        ui.key(c, "method-diff-rows");
        const body = ui.div(c).column().wFull().h(100).grow().rounded(8).bg(v.bg).clip();
        defer body.end();
        if (compact) {
            for (s.result.rows.items, 0..) |row, i| s.renderRow(c, row, i, true);
        } else {
            var rows = ui.list(c, .{ .count = s.result.rows.items.len, .row_height = 32, .height = .{ .px = 120 }, .scroll_to = if (resized) 0 else null });
            defer rows.end();
            while (rows.next()) |i| s.renderRow(c, s.result.rows.items[i], i, false);
        }
    }

    fn renderRow(s: *State, c: *C, row: diff.Row, i: usize, compact: bool) void {
        ui.keyInt(c, i);
        const color = switch (row.kind) {
            .equal => v.muted,
            .changed => v.gold,
            .removed => v.red,
            .added => v.mint,
        };
        const line = ui.div(c).row().wFull().h(if (compact) 58 else 32).itemsCenter().gap(6).px(7).bg(if (row.kind == .equal) v.bg else color.alpha(0.07));
        defer line.end();
        v.mono(c, switch (row.kind) {
            .equal => "=",
            .changed => "~",
            .removed => "−",
            .added => "+",
        }, 13, color);
        if (compact) {
            const pair = ui.div(c).column().w(0).grow().hFull().gap(2).clip();
            v.mono(c, s.text(0, row, c), 12, if (row.kind == .removed) v.red else v.ink);
            v.mono(c, s.text(1, row, c), 12, if (row.kind == .added) v.mint else v.ink);
            pair.end();
        } else {
            const left = ui.div(c).w(0).grow().hFull().clip();
            v.mono(c, s.text(0, row, c), 12, if (row.kind == .removed) v.red else v.ink);
            left.end();
            ui.div(c).w(1).hFull().bg(v.border).end();
            const right = ui.div(c).w(0).grow().hFull().clip();
            v.mono(c, s.text(1, row, c), 12, if (row.kind == .added) v.mint else v.ink);
            right.end();
        }
    }
};
