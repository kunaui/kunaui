const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const assembly = @import("assembly.zig");
const globals = @import("globals.zig");
const eql = std.mem.eql;

const Symbol = struct {
    address: u64,
    original: []const u8,
    kind: enum { current, callee, global },

    fn title(s: Symbol) []const u8 {
        return switch (s.kind) {
            .current => "重命名函数",
            .callee => "重命名被调函数",
            .global => "重命名全局变量",
        };
    }
};

fn callee(w: *const W, address: u64) ?Symbol {
    if (w.map.imports.contains(address)) return null;
    if (w.map.function(w, address)) |f| if (f.address == address) return .{ .address = address, .original = f.name, .kind = .callee };
    return .{ .address = address, .original = w.book.managed.name(address) orelse return null, .kind = .callee };
}

fn selected(w: *const W) ?Symbol {
    if (globals.selected(w)) |g| return .{ .address = g.address.?, .original = g.name, .kind = .global };
    // 点中数字时只接受该操作数，不能误改当前函数。
    if (assembly.selected(w)) |number| {
        const t = assembly.renameTarget(w, number) orelse return null;
        return if (t.data) null else callee(w, t.addr);
    }
    if (w.current.kind == .pseudocode) {
        const page = w.page() orelse return null;
        if (w.source.selected(page)) |token| {
            if (token.is("global")) return null;
            if (token.function) |addr| {
                if (addr != w.current.address) return callee(w, addr);
            }
        }
    }
    if (w.symbol()) |f| return .{ .address = f.address, .original = f.name, .kind = .current };
    return .{ .address = w.current.address, .original = w.book.managed.name(w.current.address) orelse return null, .kind = .current };
}

pub fn available(w: *const W) bool {
    return selected(w) != null;
}

pub fn prepare(w: *W) bool {
    const s = selected(w) orelse return false;
    w.rename_target = s.address;
    return true;
}

pub fn name(w: *const W) []const u8 {
    const s = selected(w).?;
    return if (s.kind == .global) w.book.label(s.address, s.original) else w.book.codeLabel(s.address, s.original);
}

pub fn title(w: *const W) []const u8 {
    const s = selected(w) orelse return "重命名";
    return s.title();
}

pub fn hint(w: *const W, c: *ui.Context) []const u8 {
    const s = selected(w) orelse return "目标已变更，请重新选择。";
    if (s.kind != .global and w.book.managed.name(s.address) != null) return c.print("0x{x} · 留空恢复 IL2CPP 名称 · 原名 {s}", .{ s.address, s.original });
    return c.print("0x{x} · 原名 {s} · 留空恢复原名", .{ s.address, s.original });
}

pub fn validate(w: *const W, address: u64, text: []const u8) !void {
    return validateScoped(w, address, address, text);
}

pub fn validateScoped(w: *const W, address: u64, owner: u64, text: []const u8) !void {
    const n1: @import("notes.zig").Note = .{ .address = address, .owner = owner, .alias = text };
    if (!n1.validAlias()) return error.InvalidName;
    for (text) |ch| if (ch <= ' ' or ch == 127) return error.InvalidName;
    if (text.len == 0) return;
    if (globals.conflicting(w, address, text)) return error.GlobalConflict;
    if (w.book.managed.resolve(text)) |va| if (va != address) return error.FunctionConflict;
    if (w.cached(.object)) |page| {
        for (page.object.?.imports) |item| {
            if (item.address != address and eql(u8, item.name, text)) return error.ImportConflict;
        }
    }
    for (w.functions()) |f| {
        if (f.address != address and eql(u8, f.name, text)) return error.FunctionConflict;
    }
    // 离线数据库中可能只有标注，没有完整符号表。
    for (w.book.rows.items) |n| {
        if (n.local() and owner != address and n.owner != owner) continue;
        if (n.address != address and eql(u8, n.alias, text)) return if (n.data) error.GlobalConflict else error.FunctionConflict;
    }
}

pub fn apply(w: *W, text: []const u8) bool {
    const symbol = selected(w);
    if (symbol == null or symbol.?.address != w.rename_target) {
        w.dialog_error = "目标已变更，请重新选择。";
        return false;
    }
    const s = symbol.?;
    return applyAt(w, s.address, s.original, s.kind == .global, text);
}

pub fn applyAt(w: *W, address: u64, original: []const u8, data: bool, text: []const u8) bool {
    _ = set(w, address, original, data, text) catch |err| {
        w.dialog_error = switch (err) {
            error.InvalidName => "名称不能包含空白或控制字符，最多 128 字节。",
            error.GlobalConflict => "已有同名全局变量。",
            error.FunctionConflict => "已有同名函数，请换一个名称。",
            error.ImportConflict => "已有同名导入符号。",
        };
        return false;
    };
    return true;
}

pub fn set(w: *W, address: u64, original: []const u8, data: bool, text: []const u8) !bool {
    var n = w.book.at(address);
    const alias = if (eql(u8, original, text) or (!data and eql(u8, w.book.managed.name(address) orelse "", text))) "" else text;
    if (eql(u8, n.alias, alias)) return false;
    try validate(w, address, alias);
    n.data = data;
    n.owner = address;
    n.alias = alias;
    @import("edit_history.zig").note(w, n);
    w.book.put(w.engine.gpa, n);
    if (!data) {
        w.filter();
        if (w.current.symbol) |idx| w.highlight = std.mem.findScalar(usize, w.matches.items, idx) orelse 0;
    }
    @import("notes.zig").changed(w, data);
    return true;
}
