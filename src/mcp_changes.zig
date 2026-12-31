const std = @import("std");
const W = @import("workspace.zig").Workspace;
const history = @import("mcp_history.zig");
const source = @import("source.zig");
const A = std.mem.Allocator;
const eql = std.mem.eql;

pub const Batch = struct {
    id: u64 = 0,
    rows: []const Row = &.{},
};

pub const Row = struct {
    kind: enum { alias, comment, name, variable_type, prototype, removed, global, declaration },
    address: ?u64,
    data: bool = false,
    variable: []const u8 = "",
    before: []const u8,
    after: []const u8,

    pub fn title(row: Row) []const u8 {
        return switch (row.kind) {
            .alias => if (row.data) "全局名称" else "函数名称",
            .comment => "地址注释",
            .name => "变量名称",
            .variable_type => "变量类型",
            .prototype => "函数签名",
            .removed => "撤销源码修改",
            .global => "全局类型",
            .declaration => "本地类型",
        };
    }
};

fn original(w: *const W, addr: u64) []const u8 {
    if (@import("globals.zig").original(w, addr)) |s| return s;
    return if (w.map.function(w, addr)) |f| f.name else "原名";
}

fn oldType(a: A, page: *const @import("kuna.zig").Snapshot, previous: []const source.Edit, target: []const u8) ![]const u8 {
    var name = target;
    var i = previous.len;
    while (i > 0) {
        i -= 1;
        const item = previous[i];
        if (item.kind == .type and eql(u8, item.target, name)) return item.value;
        if (item.kind == .name and eql(u8, item.value, name)) name = item.target;
    }
    for (page.index.locals) |local| {
        if (eql(u8, page.index.tokens[local.token].text, name)) return a.dupe(u8, local.type_name);
    }
    return "";
}

fn signature(a: A, page: *const @import("kuna.zig").Snapshot) ![]const u8 {
    const h = source.Header.from(page) orelse return "";
    return std.mem.concat(a, u8, &.{ h.line[0..h.position], h.insert, h.line[h.position..] });
}

fn function(a: A, w: *const W, rows: *std.ArrayList(Row), code: history.Code) !void {
    const old = code.edits.before;
    const new = code.edits.after;
    if (new.len < old.len) {
        const removed = old[old.len - 1];
        const description = if (removed.target.len == 0) removed.value else try std.fmt.allocPrint(a, "{s} → {s}", .{ removed.target, removed.value });
        try rows.append(a, .{ .kind = .removed, .address = code.address, .before = description, .after = "已移除此项修改" });
        return;
    }
    const page = w.pages.get(.{ .kind = .pseudocode, .address = code.address }).?;
    const edits = new[old.len..];
    for (edits, 0..) |edit, i| {
        if (edit.kind == .prototype) {
            try rows.append(a, .{ .kind = .prototype, .address = code.address, .before = try signature(a, page), .after = edit.value });
            continue;
        }
        const rename = edit.kind == .name;
        var name = if (rename) edit.value else edit.target;
        for (edits[i + 1 ..]) |next| {
            if (next.kind == .name and eql(u8, next.target, name)) name = next.value;
        }
        try rows.append(a, .{
            .kind = if (rename) .name else .variable_type,
            .address = code.address,
            .variable = name,
            .before = if (rename) edit.target else try oldType(a, page, edits[0..i], edit.target),
            .after = edit.value,
        });
    }
}

// 名称、注释与声明按最终落库值比较，借用事务内存。
pub fn collect(a: A, w: *const W, step: history.Saved) ![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    try rows.ensureTotalCapacity(a, step.annotations.len + step.functions.len + step.globals.len);
    for (step.annotations) |note| {
        const from = note.before;
        const to = note.after;
        if (!eql(u8, from.alias, to.alias)) {
            const fallback = if (from.alias.len == 0 or to.alias.len == 0) try a.dupe(u8, original(w, to.address)) else "";
            try rows.append(a, .{ .kind = .alias, .data = to.data, .address = to.address, .before = if (from.alias.len == 0) fallback else from.alias, .after = if (to.alias.len == 0) fallback else to.alias });
        }
        if (!eql(u8, from.comment, to.comment)) try rows.append(a, .{ .kind = .comment, .data = to.data, .address = to.address, .before = from.comment, .after = to.comment });
    }
    for (step.functions) |code| try function(a, w, &rows, code);
    for (step.globals) |g| try rows.append(a, .{ .kind = .global, .data = true, .address = g.address, .before = if (g.before.len == 0) "自动推断" else g.before, .after = if (g.after.len == 0) "自动推断" else g.after });
    if (step.library) |lib| {
        // MCP 仅就地更新声明或在末尾追加。
        const before = try source.declarations(a, lib.before);
        const after = try source.declarations(a, lib.after);
        for (after, 0..) |decl, i| {
            const old = if (i < before.len) before[i] else "";
            if (!eql(u8, old, decl)) try rows.append(a, .{ .kind = .declaration, .address = null, .before = old, .after = decl });
        }
    }
    return rows.items;
}
