const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const source = @import("source.zig");
const convention = @import("convention.zig");
const types = @import("types.zig");
const v = @import("style.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const ws = " \t\r\n";
pub const max_bytes = 32768;
pub const max_count = 128;
pub const too_many = "一次最多 128 条签名，共 32 KiB。请分批处理。";

pub const Declaration = union(enum) {
    signature: source.Signature,
    problem: []const u8,

    pub fn parse(a: Allocator, target: convention.Target, text: []const u8) Declaration {
        const sig = source.Signature.parse(a, text) catch |err| return .{ .problem = switch (err) {
            error.InvalidAddress => "请用 0x地址: 指定函数入口。",
            error.SignatureTooLong => "单条签名最多 1024 字节。",
            error.InvalidSignature => "请输入一条完整的 C 函数声明。",
            error.InvalidConvention => convention.invalid,
            error.OutOfMemory => @panic("OOM"),
        } };
        if (!target.accepts(sig.model)) return .{ .problem = convention.unsupported };
        return .{ .signature = sig };
    }
};

const Entry = struct {
    start: usize,
    end: usize,
    address: ?u64 = null,
    name: []const u8 = "",
    value: []const u8 = "",
    problem: ?[]const u8 = null,

    const State = enum { invalid, fresh, update, unchanged, full };

    fn state(row: Entry, w: *const W) State {
        if (row.problem != null) return .invalid;
        const page = w.pages.get(.{ .kind = .pseudocode, .address = row.address.? }) orelse return .fresh;
        if (source.Header.from(page)) |header| {
            if (header.matches(row.value)) return .unchanged;
        }
        const edits = page.request.edits;
        var i = edits.len;
        while (i > 0) {
            i -= 1;
            if (edits[i].parameter) break;
            if (edits[i].kind != .prototype) continue;
            if (eql(u8, edits[i].value, row.value)) return .unchanged;
            break;
        }
        return if (edits.len >= source.limit) .full else .update;
    }
};

const Match = struct { address: ?u64 = null, ambiguous: bool = false };

pub const Preview = struct {
    storage: ?std.heap.ArenaAllocator = null,
    virtual: ?@import("virtual_signatures.zig").Draft = null,
    text: []const u8 = "",
    entries: []const Entry = &.{},
    problem: ?[]const u8 = null,

    pub fn deinit(p: *Preview) void {
        if (p.storage) |arena| arena.deinit();
        p.* = .{};
    }

    // 只为输入中的名字建索引，声明变动时扫描一次函数表。
    fn refresh(p: *Preview, w: *const W) void {
        const input = w.input.text();
        if (input.len > max_bytes) {
            p.deinit();
            p.problem = too_many;
            return;
        }
        if (p.storage != null and eql(u8, input, p.text)) return;
        p.deinit();
        if (input.len == 0) return;
        p.storage = .init(w.engine.gpa);
        const a = p.storage.?.allocator();
        p.text = a.dupe(u8, input) catch @panic("OOM");
        p.resolve(w, a) catch |err| switch (err) {
            error.TooManySignatures => p.problem = too_many,
            error.OutOfMemory => @panic("OOM"),
        };
    }

    fn resolve(p: *Preview, w: *const W, a: Allocator) !void {
        var entries: std.ArrayList(Entry) = .empty;
        var names: std.StringHashMapUnmanaged(Match) = .empty;
        var addresses: std.AutoHashMapUnmanaged(u64, ?[]const u8) = .empty;
        const target = convention.Target.current(w);
        var offset: usize = 0;
        while (offset < p.text.len) {
            const rest = std.mem.trimStart(u8, p.text[offset..], ws);
            if (rest.len == 0) break;
            if (entries.items.len >= max_count) return error.TooManySignatures;
            const start = p.text.len - rest.len;
            const end = std.mem.findScalar(u8, rest, ';') orelse {
                try entries.append(a, .{ .start = start, .end = p.text.len, .problem = "声明末尾缺少分号。" });
                break;
            };
            offset = start + end + 1;
            const row = try entries.addOne(a);
            row.* = .{ .start = start, .end = offset };
            const sig = switch (Declaration.parse(a, target, rest[0..end])) {
                .signature => |sig| sig,
                .problem => |msg| {
                    row.problem = msg;
                    continue;
                },
            };
            row.name = sig.name;
            row.value = sig.value;
            row.address = sig.address;
            if (sig.address) |addr| {
                try addresses.put(a, addr, null);
            } else try names.put(a, sig.name, .{});
        }
        if (names.count() != 0 or addresses.count() != 0) {
            for (w.functions()) |f| {
                if (addresses.getPtr(f.address)) |slot| slot.* = f.name;
                if (names.getPtr(f.name)) |match| {
                    if (match.address != null and match.address != f.address) match.ambiguous = true;
                    match.address = f.address;
                }
            }
        }
        for (entries.items, 0..) |*row, i| {
            if (row.problem != null) continue;
            if (row.address) |addr| {
                if (addresses.get(addr).?) |name| {
                    if (name.len != 0) row.name = name;
                } else if (!w.pages.contains(.{ .kind = .pseudocode, .address = addr })) {
                    row.problem = "找不到该函数入口。";
                    continue;
                }
            } else {
                const match = names.get(row.name).?;
                if (match.ambiguous or match.address == null) {
                    row.problem = if (match.ambiguous) "存在重名函数，请指定地址。" else "未找到原始符号，请检查名称或指定地址。";
                    continue;
                }
                row.address = match.address;
            }
            for (entries.items[0..i]) |other| {
                if (other.address == row.address) {
                    row.problem = "重复指定了同一个函数。";
                    break;
                }
            }
        }
        p.entries = entries.items;
    }
};

pub fn open(w: *W) void {
    w.types.preview.deinit();
    w.types.success = false;
    w.types.message.clear();
    w.input.want_selection = null;
}

fn report(w: *W, text: []const u8) void {
    w.types.success = false;
    w.types.message.set(text);
}

fn earlier(_: void, lhs: *kuna.Snapshot, rhs: *kuna.Snapshot) bool {
    return lhs.request.address < rhs.request.address;
}

fn importKnown(w: *W, a: Allocator) void {
    var pages: std.ArrayList(*kuna.Snapshot) = .empty;
    var it = w.pages.ofKind(.pseudocode);
    while (it.next()) |slot| {
        if (pages.items.len >= max_count) return report(w, too_many);
        pages.append(a, slot.*) catch @panic("OOM");
    }
    if (pages.items.len == 0) return report(w, "还没有伪代码缓存，请先导入当前函数。");
    std.mem.sort(*kuna.Snapshot, pages.items, {}, earlier);
    append(w, a, pages.items);
}

pub fn insertCurrent(w: *W) void {
    var arena = std.heap.ArenaAllocator.init(w.engine.gpa);
    defer arena.deinit();
    append(w, arena.allocator(), &.{w.cached(.pseudocode).?});
}

// 一次追加，保留用户已经写好的声明。
fn append(w: *W, a: Allocator, pages: []const *kuna.Snapshot) void {
    const preview = &w.types.preview;
    preview.refresh(w);
    if (preview.problem) |msg| return report(w, msg);
    const n = w.input.text().len;
    const draft = std.mem.trimEnd(u8, w.input.text(), ws);
    if (draft.len != 0 and draft[draft.len - 1] != ';') return report(w, "请先补齐末尾的分号，再导入签名。");
    var extra: std.ArrayList(u8) = .empty;
    var added: usize = 0;
    outer: for (pages) |page| {
        const addr = page.request.address;
        for (preview.entries) |row| {
            if (row.address == addr and row.problem == null) continue :outer;
        }
        const decl = source.Header.from(page) orelse {
            var buf: [100]u8 = undefined;
            return report(w, std.fmt.bufPrint(&buf, "无法提取 0x{x} 的签名，本次未导入。", .{addr}) catch unreachable);
        };
        added += 1;
        if (preview.entries.len + added > max_count or n + extra.items.len + decl.line.len + decl.insert.len > max_bytes) return report(w, too_many);
        if (n != 0 or extra.items.len != 0) extra.append(a, '\n') catch @panic("OOM");
        extra.print(a, "0x{x}: {s}{s}{s};", .{ addr, decl.line[0..decl.position], decl.insert, decl.line[decl.position..] }) catch @panic("OOM");
    }
    if (n + extra.items.len > max_bytes) return report(w, too_many);
    if (added == 0) return report(w, "所选函数都已在列表中。");
    if (w.input.insert(n, extra.items) != extra.items.len) @panic("OOM");
    w.input.want_caret = w.input.text().len;
    w.input.focus();
    var buf: [128]u8 = undefined;
    w.types.message.set(std.fmt.bufPrint(&buf, "已导入 {d} 条，保留列表中已有的 {d} 条。", .{ added, pages.len - added }) catch unreachable);
    w.types.success = true;
}

fn toolbar(w: *W, c: *ui.Context) void {
    const row = ui.div(c).row().wFull().itemsCenter().gap(6);
    defer row.end();
    if (v.button(c, "", "导入当前", "", false)) {
        if (w.cached(.pseudocode) != null) {
            insertCurrent(w);
        } else if (w.offline) {
            report(w, "离线 · 请先关联原文件。");
        } else if (w.symbol() == null) {
            report(w, "请先选择一个函数。");
        } else if (w.busy()) {
            report(w, "正在分析，请稍后再导入。");
        } else {
            return w.types.fetchCurrent(w);
        }
    }
    if (v.button(c, "", "导入已缓存", "", false)) importKnown(w, c.alloc());
    v.space(c);
    if (v.button(c, "", "清空", "", false)) {
        w.input.clear();
        w.input.focus();
        open(w);
    }
}

fn showEntry(w: *W, c: *ui.Context, row: Entry, index: usize, state: Entry.State) void {
    const number = c.print("{d}", .{index + 1});
    ui.key(c, number);
    const box = ui.div(c).row().wFull().h(26).px(5).itemsCenter().gap(8).rounded(4).hover(v.hover).control();
    defer box.end();
    v.mono(c, number, 12, v.faint);
    if (row.address) |addr| v.mono(c, c.print("0x{x}", .{addr}), 12, v.blue);
    if (row.name.len > 0) {
        const name = ui.div(c).grow().clip();
        v.text(c, row.name, 13, v.ink);
        name.end();
    } else v.space(c);
    const label = switch (state) {
        .invalid => row.problem.?,
        .fresh => "新建伪代码",
        .update => "更新签名",
        .unchanged => "未变化",
        .full => "已有 64 条修改，请先撤销。",
    };
    v.text(c, label, 12, switch (state) {
        .invalid, .full => v.red,
        .unchanged => v.faint,
        else => v.mint,
    });
    if (box.clicked()) {
        w.input.want_selection = .{ row.start, row.end };
        w.input.focus();
    }
}

pub fn view(w: *W, c: *ui.Context) void {
    const library = &w.types;
    const compact = c.size.w < 600;
    // 长按生成预览的快捷键不能连带提交。
    const submit = c.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true }) and !c.input.repeat;
    if (library.preview.virtual) |*draft| return draft.view(w, c, submit);
    if (library.batch == null) toolbar(w, c);
    ui.text(c, "按原始符号匹配，每条声明以分号结尾。重名或无名函数可指定入口，如 0x401000: int check(int x);", .{ .size = 12, .color = v.muted, .wrap = true });
    {
        const edit = ui.div(c).column().wFull().h(70).grow().bg(v.bg).rounded(9).border(v.border).p(10).clip();
        defer edit.end();
        const body = ui.div(c).column().wFull().grow().scrollY();
        defer body.end();
        if (library.batch == null) {
            types.declarationsField(w, c, submit, "int check(int x);\nvoid reset(void);");
            if (body.clicked()) w.input.focus();
        } else ui.text(c, w.input.text(), .{ .size = 14, .mono = true, .wrap = true, .color = v.muted });
    }
    if (library.batch) |batch| {
        const address = batch.requests[batch.done].address;
        v.text(c, c.print("正在分析 {d}/{d} · 0x{x} · Esc 取消", .{ batch.done + 1, batch.requests.len, address }), 13, v.mint);
        return;
    }
    const p = &library.preview;
    p.refresh(w);
    var changes: [max_count]types.Change = undefined;
    var changed: usize = 0;
    var invalid: usize = 0;
    if (p.problem) |msg| {
        v.text(c, msg, 13, v.red);
    } else if (p.entries.len != 0) {
        const list = ui.div(c).column().wFull().maxH(if (c.size.h < 550) 56 else 130).scrollY();
        defer list.end();
        for (p.entries, 0..) |row, i| {
            const state = row.state(w);
            switch (state) {
                .invalid, .full => invalid += 1,
                .unchanged => {},
                .update, .fresh => {
                    changes[changed] = .{ .address = row.address.?, .value = row.value };
                    changed += 1;
                },
            }
            showEntry(w, c, row, i, state);
        }
    }
    const message = library.message.text();
    if (message.len > 0) {
        const msg = ui.div(c).column().wFull().maxH(if (c.size.h < 550) 36 else 64).scrollY();
        ui.text(c, message, .{ .size = 13, .wrap = true, .color = if (library.success) v.mint else v.red });
        msg.end();
    } else if (p.problem == null) {
        ui.text(c, "新签名会覆盖参数修改，保留局部变量修改。任一失败，整批不变。", .{ .size = 12, .color = v.muted, .wrap = true });
    }
    const footer = ui.div(c).row().wFull().itemsCenter().gap(6);
    defer footer.end();
    v.text(c, c.print("待更新 {d} · 错误 {d}", .{ changed, invalid }), 12, if (invalid == 0) v.muted else v.red);
    v.space(c);
    if (w.offline) {
        v.text(c, "离线 · 请先关联原文件", 12, v.gold);
    } else if (w.busy()) {
        v.text(c, "分析中…", 13, v.muted);
    } else if (v.button(c, "", "应用签名", if (compact) "" else "Ctrl+Enter", true) or submit) {
        if (p.problem != null) return;
        if (invalid > 0) return report(w, "请先修正列表中的错误。点击预览行可选中声明。");
        if (changed == 0) return report(w, if (p.entries.len == 0) "请先输入或导入签名。" else "没有需要更新的签名。");
        library.applySignatures(w, changes[0..changed]);
    }
}
