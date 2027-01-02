const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const kinds = [_]kuna.Kind{ .assembly, .hex, .graph, .pseudocode };
const max_size = 1024 * 1024;

pub fn available(w: *const W) bool {
    if (w.database != null or w.busy() or w.offline or w.current.symbol == null) return false;
    return switch (w.current.kind) {
        .assembly, .pseudocode, .hex, .graph => true,
        else => false,
    };
}

pub fn open(w: *W) void {
    const f = w.symbol().?;
    setEnd(w, f.address +| f.size);
    w.bounds.limit = limit(w, f.address);
    w.bounds.problem.clear();
}

fn setEnd(w: *W, end: u64) void {
    var buf: [20]u8 = undefined;
    w.input.set(std.fmt.bufPrint(&buf, "0x{x}", .{end}) catch unreachable);
    w.input.want_selection = .{ 0, w.input.text().len };
    w.input.focus();
}

fn limit(w: *const W, start: u64) u64 {
    var upper = start +| max_size;
    for (w.functions()) |f| {
        if (f.address > start) upper = @min(upper, f.address);
    }
    if (w.cached(.object)) |obj| {
        for (obj.object.?.sections) |sec| {
            const base = sec.address orelse continue;
            if (sec.code and start >= base and start - base < sec.size) upper = @min(upper, base +| sec.size);
        }
    }
    return upper;
}

fn check(w: *const W, f: kuna.Function, end: u64) ?[]const u8 {
    if (end <= f.address) return "结束地址必须大于函数入口。";
    if (end == f.address +| f.size) return "当前边界未改变。";
    if (end > w.bounds.limit) return "超出代码节、下一函数入口或 1 MiB 上限。";
    if (w.definitions.overlap(f.address, end) != null) return "范围包含独立代码，请先取消代码定义。";
    if (w.cached(.assembly)) |page| {
        if (page.instructionAt(end)) |idx| {
            const ins = page.instructions[idx];
            if (end > ins.address and end - ins.address < ins.bytes.len / 2) return "结束地址落在指令中间。";
        }
    }
    const old_end = if (w.cached(.hex)) |p| p.start +| p.count() else f.address +| f.size;
    if (end < old_end and !w.data_defs.fits(f.address, end, old_end)) return "新范围会截断已定义数据，请先清除对应定义。";
    return null;
}

// 只在手动指定了边界时约束反编译。普通反编译沿用引擎发现的范围。
pub fn constrained(w: *const W, req: kuna.Request) kuna.Request {
    if (req.kind != .pseudocode or !w.bounds.modified) return req;
    var result = req;
    for (w.functions()) |f| {
        if (f.address == req.address) {
            result.extent = if (f.manual or f.original_size != null) f.size else null;
            break;
        }
    }
    return result;
}

pub const State = struct {
    limit: u64 = 0,
    modified: bool = false,
    running: bool = false,
    problem: ui.TextBuffer = .{},
    index: usize = 0,
    size: u64 = 0,
    staged: [kinds.len]?*kuna.Snapshot = @splat(null),
    functions: ?[]kuna.Function = null,
    function_capacity: usize = 0,
    creation: ?kuna.Function = null,

    pub fn deinit(s: *State, _: std.mem.Allocator) void {
        s.abort();
        s.problem.deinit();
    }

    pub fn abort(s: *State) void {
        for (&s.staged) |*slot| {
            if (slot.*) |page| page.destroy();
            slot.* = null;
        }
        s.running = false;
        s.creation = null;
    }

    fn fail(s: *State, text: []const u8) void {
        s.problem.set(text);
        s.abort();
    }

    pub fn create(s: *State, w: *W, f: kuna.Function) void {
        if (w.auto.running) w.cancel();
        s.creation = f;
        s.start(w, f.size);
    }

    fn start(s: *State, w: *W, size: u64) void {
        if (w.auto.running) w.cancel();
        w.linear.stop();
        s.problem.clear();
        s.index = 0;
        s.size = size;
        s.running = true;
        s.next(w);
    }

    fn next(s: *State, w: *W) void {
        const entry = s.creation orelse w.symbol().?;
        const info = w.inventory.?.request;
        while (s.index < kinds.len) : (s.index += 1) {
            const kind = kinds[s.index];
            const old = w.pages.get(.{ .kind = kind, .address = entry.address });
            if (kind != .assembly and (old == null or (s.creation != null and !entry.manual))) continue;
            w.engine.start(.{
                .path = info.path,
                .stamp = info.stamp,
                .kind = kind,
                .address = entry.address,
                .size = s.size,
                .extent = if (kind == .pseudocode and (entry.manual or s.size != entry.original_size)) s.size else null,
                .edits = if (old) |page| page.request.edits else &.{},
            }, w.types.declarations(w)) catch |err| return s.fail(@errorName(err));
            w.loading = kind;
            return;
        }
        s.commit(w);
    }

    pub fn accept(s: *State, w: *W, page: *kuna.Snapshot) void {
        s.staged[s.index] = page;
        if (page.problem) |text| return s.fail(text);
        if (s.index == 0) {
            const ins = page.instructions;
            if (ins.len == 0 or ins[0].address != page.request.address) return s.fail("无法在入口处解码。已保留原边界。");
            if ((s.creation != null or w.symbol().?.manual) and !@import("definitions.zig").complete(page, s.size)) return s.fail("范围未能连续解码为完整指令，未应用更改。");
            const last = ins[ins.len - 1];
            if (s.size != 0 and (page.truncated or last.address +| (last.bytes.len / 2) != page.request.address + s.size)) return s.fail("结束地址未对齐完整指令或分析被截断。已保留原边界。");
        }
        s.index += 1;
        s.next(w);
    }

    // 重分析使用原来的变量与签名。全部成功后再整体替换。
    fn commit(s: *State, w: *W) void {
        const a = w.engine.gpa;
        const inv = w.inventory.?;
        const f = s.creation orelse w.symbol().?;
        const refreshing = w.dialog == .reanalyze;
        if (s.creation == null and !refreshing) {
            const original = f.original_size orelse f.size;
            if (s.functions == null) s.functions = inv.arena.allocator().dupe(kuna.Function, inv.functions) catch @panic("OOM");
            for (s.functions.?) |*item| {
                if (item.address != f.address) continue;
                item.original_size = if (original == s.size) null else original;
                item.size = s.size;
            }
            inv.functions = s.functions.?;
            if (w.pages.store) |store| store.functions = null;
            s.modified = true;
        }
        w.diagram.reset();
        for (w.tabs.previews[0..w.tabs.len]) |*p| p.diagram.reset();
        w.tabs.clearViewports();
        w.find.pages = null;
        w.find.hits.clearRetainingCapacity();
        w.frame.page = null;
        w.linear.dirty = true;
        for (&s.staged) |*slot| {
            const page = slot.* orelse continue;
            const key = @import("project.zig").Key{ .kind = page.request.kind, .address = f.address };
            const entry = w.pages.getOrPut(a, key) catch @panic("OOM");
            if (entry.found_existing) {
                const old = entry.value_ptr.*;
                if (key.kind == .pseudocode) {
                    page.restored_edits = old.restored_edits;
                    w.source_diff.record(a, f.address, old.code, page.code);
                }
                old.destroy();
            }
            entry.value_ptr.* = page;
            slot.* = null;
        }
        s.running = false;
        w.saved = false;
        w.book.dirty = true;
        w.recovery.changed();
        w.dialog = null;
        w.register_name = "";
        if (s.creation != null) {
            s.creation = null;
            return @import("definitions.zig").commit(w, f);
        }
        w.map.deinit(a);
        w.filter();
        const cursor = w.panels.byte orelse w.selected_address;
        const loc = &w.history[w.cursor];
        loc.focus = if (cursor >= f.address and cursor - f.address < s.size) cursor else null;
        loc.byte = loc.focus;
        w.visit(loc.*);
        if (refreshing) w.output.add(w, false, "重新分析函数 · 0x{x}", .{f.address}) else w.output.add(w, false, "函数范围 0x{x} · {d} → {d} B", .{ f.address, f.size, s.size });
    }
};

pub fn refresh(w: *W, c: *ui.Context) void {
    const f = w.symbol() orelse return w.dismiss(c);
    const s = &w.bounds;
    v.mono(c, w.book.name(f), 15, v.ink);
    v.mono(c, c.print("0x{x}    {d} B", .{ f.address, f.size }), 13, v.muted);
    v.rule(c);
    ui.text(c, "从原文件重新读取反汇编，刷新已缓存的字节、控制流图和伪代码。保留函数边界、标注和变量编辑。", .{ .size = 13, .color = v.ink, .wrap = true });
    if (s.running) v.text(c, "正在分析，完成后统一替换…", 13, v.accent) else if (s.problem.text().len != 0) ui.text(c, s.problem.text(), .{ .size = 12, .color = v.red, .wrap = true });
    v.space(c);
    const row = ui.div(c).row().wFull().itemsCenter().gap(10);
    defer row.end();
    v.space(c);
    if (v.button(c, "", if (s.running) "取消分析" else "取消", "", false)) return w.dismiss(c);
    if (!s.running and !w.offline and (v.button(c, "", "开始分析", "Enter", true) or c.input.key == .enter)) s.start(w, f.size);
}

pub fn view(w: *W, c: *ui.Context) void {
    const s = &w.bounds;
    const f = w.symbol().?;
    const original = f.original_size orelse f.size;
    const narrow = c.size.w < 560;
    {
        const row = ui.div(c).row().h(26).wFull().gap(12).itemsCenter().clip();
        defer row.end();
        v.mono(c, c.print("0x{x}", .{f.address}), 14, v.accent);
        v.mono(c, w.book.name(f), 14, v.ink);
    }
    v.rule(c);
    v.text(c, "结束地址（不含）", 13, v.ink);
    if (s.running) {
        v.mono(c, c.print("0x{x}", .{f.address + s.size}), 14, v.ink);
        v.text(c, "正在校验指令并更新已缓存的视图…", 13, v.muted);
        v.space(c);
        if (v.button(c, "", "取消分析", "Esc", false)) w.dismiss(c);
        return;
    }
    const field = ui.textField(c, &w.input, .{ .mono = true, .width = .fill, .placeholder = "十六进制地址" });
    if (field.changed) s.problem.clear();
    const raw = std.mem.trim(u8, w.input.text(), " \t");
    const end = std.fmt.parseInt(u64, if (std.ascii.startsWithIgnoreCase(raw, "0x")) raw[2..] else raw, 16) catch null;
    const issue = if (end) |addr| check(w, f, addr) else "请输入有效的十六进制地址。";
    v.mono(c, c.print("{d} B  →  {d} B     上限 0x{x}", .{ f.size, (end orelse 0) -| f.address, s.limit }), 12, v.muted);
    {
        const row = ui.div(c).row().wFull().gap(8).itemsCenter();
        defer row.end();
        if (w.cached(.assembly)) |page| {
            if (page.instructionAt(w.selected_address)) |i| {
                const ins = page.instructions[i];
                if (v.button(c, "", "至选中指令末尾", "", false)) return setEnd(w, ins.address +| ins.bytes.len / 2);
            }
        }
        if (f.original_size != null and v.button(c, "", "原始边界", "", false)) return setEnd(w, f.address +| original);
    }
    const problem = if (s.problem.text().len != 0) s.problem.text() else issue;
    ui.text(c, problem orelse "保留函数入口，按新范围重新分析。失败时保留原结果。", .{ .size = 13, .color = if (problem != null and end != f.address +| f.size) v.gold else v.muted, .wrap = true });
    v.space(c);
    const actions = ui.div(c).row().wFull().itemsCenter().gap(10);
    defer actions.end();
    v.space(c);
    if (v.button(c, "", "取消", "", false)) return w.dismiss(c);
    if (issue == null and (v.button(c, "", "应用边界", if (narrow) "" else "Enter", true) or field.submitted)) s.start(w, end.? - f.address);
}
