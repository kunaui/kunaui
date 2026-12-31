const std = @import("std");
const ui = @import("nanoui").ui;
const v = @import("style.zig");
const W = @import("workspace.zig").Workspace;
const layout = @import("type_layout.zig");
const source = @import("source.zig");
const Global = source.Global;
const A = std.mem.Allocator;
const eq = std.mem.eql;
const limit = 256;

fn valid(kind: []const u8) bool {
    return kind.len <= 128 and layout.validType(kind) and !eq(u8, kind, "void");
}

pub fn validate(rows: []const Global) !void {
    if (rows.len > limit) return error.InvalidDatabase;
    for (rows, 0..) |row, i| {
        if (!source.identifier(row.name) or !valid(row.kind)) return error.InvalidDatabase;
        if (i > 0 and rows[i - 1].address >= row.address) return error.InvalidDatabase;
    }
}

pub fn copy(a: A, rows: []const Global) ![]const Global {
    const result = try a.alloc(Global, rows.len);
    var n: usize = 0;
    errdefer {
        for (result[0..n]) |row| {
            a.free(row.name);
            a.free(row.kind);
        }
        a.free(result);
    }
    for (rows, result) |row, *dest| {
        const name = try a.dupe(u8, row.name);
        errdefer a.free(name);
        dest.* = .{ .address = row.address, .name = name, .kind = try a.dupe(u8, row.kind) };
        n += 1;
    }
    return result;
}

pub fn free(a: A, rows: []const Global) void {
    for (rows) |row| {
        a.free(row.name);
        a.free(row.kind);
    }
    a.free(rows);
}

fn lower(rows: []const Global, address: u64) usize {
    var lo: usize = 0;
    var hi = rows.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (rows[mid].address < address) lo = mid + 1 else hi = mid;
    }
    return lo;
}

pub fn get(w: *const W, address: u64) []const u8 {
    const rows = w.types.globals;
    const i = lower(rows, address);
    return if (i < rows.len and rows[i].address == address) rows[i].kind else "";
}

pub const Change = struct {
    address: u64,
    name: []const u8,
    before: []const u8,
    after: []const u8,

    pub fn validateSaved(self: Change) !void {
        if (!source.identifier(self.name) or eq(u8, self.before, self.after)) return error.InvalidDatabase;
        for ([_][]const u8{ self.before, self.after }) |kind| if (kind.len != 0 and !valid(kind)) return error.InvalidDatabase;
    }

    pub fn clone(self: Change, arena: A) !Change {
        return .{ .address = self.address, .name = try arena.dupe(u8, self.name), .before = try arena.dupe(u8, self.before), .after = try arena.dupe(u8, self.after) };
    }
};

// 使用文件中的符号名，界面别名不参与 C 语法解析。
pub fn stage(a: A, w: *const W, address: u64, raw: []const u8, changes: *std.ArrayList(Change)) !void {
    const obj = (w.cached(.object) orelse return error.MissingObjectIndex).object.?;
    const kind = std.mem.trim(u8, raw, " \t");
    if (raw.len != 0 and !valid(kind)) return error.InvalidGlobalType;
    var symbol: ?[]const u8 = null;
    for (w.explorer.globals.items) |idx| {
        const item = obj.symbols[idx];
        if (item.address != address) continue;
        if (symbol) |name| if (!eq(u8, name, item.name)) return error.AmbiguousGlobal;
        symbol = item.name;
    }
    const name = symbol orelse return error.UnknownGlobal;
    if (!source.identifier(name)) return error.InvalidGlobalName;
    for (changes.items) |item| if (item.address == address) return error.DuplicateGlobal;
    const old = get(w, address);
    if (eq(u8, old, kind)) return;
    try changes.append(a, .{ .address = address, .name = name, .before = old, .after = kind });
}

pub fn candidate(a: A, w: *const W, changes: []const Change, reverse: bool, text: []const u8) ![]const Global {
    const old = w.types.globals;
    if (changes.len == 0 and old.len == 0) return &.{};
    var rows: std.ArrayList(Global) = try .initCapacity(a, old.len + changes.len);
    rows.appendSliceAssumeCapacity(old);
    for (changes) |item| {
        const i = lower(rows.items, item.address);
        const exists = i < rows.items.len and rows.items[i].address == item.address;
        const kind = if (reverse) item.before else item.after;
        if (kind.len == 0) {
            if (exists) _ = rows.orderedRemove(i);
        } else {
            const row = Global{ .address = item.address, .name = item.name, .kind = kind };
            if (exists) rows.items[i] = row else try rows.insert(a, i, row);
        }
    }
    if (rows.items.len > limit) return error.TooManyGlobalTypes;
    if (rows.items.len == 0) return &.{};
    const obj = (w.cached(.object) orelse return error.MissingObjectIndex).object.?;
    const abi = layout.Abi.detect(obj.format, obj.arch) orelse return error.UnsupportedABI;
    const types = try layout.Types.init(a, abi, text);
    for (rows.items, 0..) |row, i| {
        const size = types.resolve(row.kind, "") orelse return error.InvalidGlobalType;
        if (i + 1 < rows.items.len and size.bytes > rows.items[i + 1].address - row.address) return error.OverlappingGlobals;
    }
    // 符号大小为零时仍检查所在节的末尾。
    var matched: [limit]bool = @splat(false);
    for (w.explorer.globals.items) |idx| {
        const item = obj.symbols[idx];
        const i = lower(rows.items, item.address.?);
        if (i == rows.items.len or rows.items[i].address != item.address.?) continue;
        const row = rows.items[i];
        if (!eq(u8, item.name, row.name)) return error.AmbiguousGlobal;
        if (matched[i]) continue;
        const bytes = types.resolve(row.kind, "").?.bytes;
        if (item.size != 0 and bytes > item.size) return error.GlobalTooLarge;
        for (obj.sections) |section| {
            const base = section.address orelse continue;
            if (row.address < base or row.address - base >= section.size) continue;
            if (bytes > section.size - (row.address - base)) return error.GlobalTooLarge;
            matched[i] = true;
            break;
        }
    }
    if (std.mem.findScalar(bool, matched[0..rows.items.len], false) != null) return error.UnknownGlobal;
    return rows.items;
}

pub fn message(err: anyerror) []const u8 {
    return switch (err) {
        error.GlobalTooLarge, error.OverlappingGlobals => "类型超过符号、节区或相邻定义的范围。",
        error.InvalidGlobalType => "请使用已知的 C 标量、指针或本地结构体类型。",
        error.InvalidGlobalName, error.AmbiguousGlobal => "此地址没有唯一的 C 符号名。",
        error.TooManyGlobalTypes => "最多定义 256 个全局变量。",
        error.UnsupportedABI => "无法确定目标 ABI。",
        else => @errorName(err),
    };
}

pub fn open(w: *W) void {
    w.types.message.clear();
    w.types.success = false;
    w.input.set(get(w, @import("globals.zig").addressOf(w).?));
    w.input.want_selection = .{ 0, w.input.text().len };
}

pub fn view(w: *W, c: *ui.Context) void {
    if (w.types.success) return w.dismiss(c);
    const item = @import("globals.zig").selected(w) orelse return w.dismiss(c);
    const addr = item.address.?;
    const header = ui.div(c).row().wFull().gap(10).itemsCenter().clip();
    v.mono(c, c.print("0x{x}", .{addr}), 13, v.accent);
    v.mono(c, item.name, 14, v.ink);
    if (item.size != 0) v.text(c, c.print("{d} B", .{item.size}), 12, v.muted);
    header.end();
    const busy = w.types.batch != null;
    var submit = false;
    if (busy or w.offline) {
        v.text(c, if (busy) "正在验证所有缓存函数…" else "离线项目只能查看类型。", 13, v.muted);
    } else {
        const field = ui.textField(c, &w.input, .{ .width = .fill, .mono = true, .placeholder = "C 类型，如 unsigned int 或 struct Pair *" });
        if (field.changed) w.types.message.clear();
        submit = field.submitted;
    }
    const kind = std.mem.trim(u8, w.input.text(), " \t");
    const sample = ui.div(c).column().wFull().bg(v.bg).rounded(6).gap(8).p(12).clip();
    v.text(c, "声明预览", 12, v.muted);
    v.mono(c, if (kind.len == 0) "由反编译器自动推断" else c.print("{s} {s};", .{ kind, item.name }), 14, v.mint);
    sample.end();
    const detail = ui.div(c).column().grow().wFull().scrollY();
    if (w.types.message.text().len != 0) v.text(c, w.types.message.text(), 13, v.red) else v.text(c, "应用后重新分析缓存的伪代码，任何一项失败都会保留原结果。", 13, v.muted);
    detail.end();
    const buttons = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer buttons.end();
    if (!busy and !w.offline and get(w, addr).len > 0 and v.button(c, "", "恢复推断", "", false)) w.input.clear();
    v.space(c);
    if (v.button(c, "", "取消", "", false)) return w.dismiss(c);
    if (busy or w.offline) return;
    if (!v.button(c, "", "应用类型", if (c.size.w < 500) "" else "Enter", true) and !submit) return;
    var changes: std.ArrayList(Change) = .empty;
    stage(c.alloc(), w, addr, w.input.text(), &changes) catch |err| return w.types.message.set(message(err));
    if (changes.items.len == 0) return w.dismiss(c);
    var tx = (@import("mcp_history.zig").Transaction.withGlobals(w, &.{}, &.{}, w.types.text, changes.items) catch @panic("OOM")).?;
    tx.origin = .global_type;
    w.types.applyTransaction(w, tx, &.{});
}
