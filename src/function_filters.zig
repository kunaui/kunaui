const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const C = ui.Context;
const Allocator = std.mem.Allocator;

const Range = struct {
    min: ?u64 = null,
    max: ?u64 = null,

    fn valid(r: Range) bool {
        return (r.min orelse 0) <= (r.max orelse std.math.maxInt(u64));
    }

    fn contains(r: Range, n: u64) bool {
        return n >= (r.min orelse 0) and n <= (r.max orelse std.math.maxInt(u64));
    }

    fn reveal(r: *Range, n: u64) void {
        if (n < (r.min orelse 0)) r.min = null;
        if (n > (r.max orelse std.math.maxInt(u64))) r.max = null;
    }
};

const Facets = struct {
    bookmark: ?bool = null,
    comment: ?bool = null,
    alias: ?bool = null,
    grouped: ?bool = null,
};

pub const Saved = struct {
    size: Range = .{},
    address: Range = .{},
    facets: Facets = .{},
    group_name: []const u8 = "",
    annotation: []const u8 = "",

    pub fn validate(s: Saved) !void {
        if (s.problem() != null) return error.InvalidDatabase;
    }

    fn problem(s: Saved) ?[]const u8 {
        if (!s.size.valid()) return "最小字节数不能大于最大字节数";
        if (!s.address.valid()) return "起始地址不能大于结束地址";
        if (s.group_name.len > 96) return "分组名最多 96 字节";
        if (s.annotation.len > 4096) return "标注关键词最多 4096 字节";
        if (s.group_name.len != 0 and s.facets.grouped == false) return "未分组的函数没有分组名";
        if (s.annotation.len != 0 and s.facets.bookmark == false and s.facets.comment == false) return "请允许书签或注释以查找标注";
        for ([_][]const u8{ s.group_name, s.annotation }) |text| {
            if (std.mem.findAny(u8, text, "\x00\r\n\t") != null) return "关键词不能包含换行或制表符";
        }
        return null;
    }

    pub fn count(s: Saved) usize {
        var n: usize = 0;
        if (s.size.min != null or s.size.max != null) n += 1;
        if (s.address.min != null or s.address.max != null) n += 1;
        inline for (@typeInfo(Facets).@"struct".field_names) |name| {
            if (@field(s.facets, name) != null) n += 1;
        }
        if (s.group_name.len != 0) n += 1;
        if (s.annotation.len != 0) n += 1;
        return n;
    }

    fn usesNotes(s: Saved) bool {
        return s.facets.bookmark != null or s.facets.comment != null or s.facets.alias != null or s.annotation.len != 0;
    }

    pub fn save(s: Saved, a: Allocator) !Saved {
        var copy = s;
        copy.group_name = try a.dupe(u8, s.group_name);
        copy.annotation = try a.dupe(u8, s.annotation);
        return copy;
    }
};

const Flags = struct {
    bookmark: bool = false,
    comment: bool = false,
    alias: bool = false,
    keyword: bool = false,

    fn add(f: *Flags, n: @import("notes.zig").Note, keyword: []const u8) void {
        f.bookmark = f.bookmark or n.marked;
        f.comment = f.comment or n.comment.len != 0;
        f.alias = f.alias or n.alias.len != 0;
        if (keyword.len != 0 and !f.keyword) f.keyword = contains(n.comment, keyword) or contains(n.label, keyword);
    }
};

fn contains(text: []const u8, keyword: []const u8) bool {
    return std.ascii.findIgnoreCase(text, keyword) != null;
}

fn groupId(w: *const W, idx: usize) u8 {
    return if (w.groups.members.len == 0) 0 else w.groups.members[idx];
}

// 指令标注归属函数。只在筛选时建索引，不跨项目保留地址或分组编号。
pub const Matcher = struct {
    rules: *const Saved,
    owners: std.AutoHashMapUnmanaged(u64, Flags) = .empty,
    groups: std.StaticBitSet(256) = .empty,

    pub fn init(w: *const W, rules: *const Saved) Matcher {
        var m: Matcher = .{ .rules = rules };
        if (rules.usesNotes()) {
            for (w.book.rows.items) |note| {
                if (note.data) continue;
                const entry = m.owners.getOrPut(w.engine.gpa, note.owner) catch @panic("OOM");
                if (!entry.found_existing) entry.value_ptr.* = .{};
                entry.value_ptr.add(note, rules.annotation);
            }
        }
        if (rules.group_name.len != 0) {
            for (w.groups.groups.items, 1..) |g, id| {
                if (contains(g.name, rules.group_name)) m.groups.set(id);
            }
        }
        return m;
    }

    pub fn deinit(m: *Matcher, a: Allocator) void {
        m.owners.deinit(a);
    }

    pub fn includes(m: *const Matcher, w: *const W, idx: usize) bool {
        const s = m.rules;
        const f = w.functions()[idx];
        if (!s.size.contains(f.size) or !s.address.contains(f.address)) return false;
        const id = groupId(w, idx);
        if (s.facets.grouped) |want| if (want != (id != 0)) return false;
        if (s.group_name.len != 0 and !m.groups.isSet(id)) return false;
        if (!s.usesNotes()) return true;
        const flags = m.owners.get(f.address) orelse Flags{};
        inline for (.{ "bookmark", "comment", "alias" }) |key| {
            if (@field(s.facets, key)) |want| if (@field(flags, key) != want) return false;
        }
        return s.annotation.len == 0 or flags.keyword;
    }
};

pub fn reveal(w: *W, idx: usize) void {
    const s = &w.criteria.active;
    const f = w.functions()[idx];
    s.size.reveal(f.size);
    s.address.reveal(f.address);
    const id = groupId(w, idx);
    if (s.facets.grouped) |want| if (want != (id != 0)) {
        s.facets.grouped = null;
    };
    if (s.group_name.len != 0 and (id == 0 or !contains(w.groups.groups.items[id - 1].name, s.group_name))) s.group_name = "";
    if (!s.usesNotes()) return;
    var flags: Flags = .{};
    for (w.book.rows.items) |n| {
        if (!n.data and n.owner == f.address) flags.add(n, s.annotation);
    }
    inline for (.{ "bookmark", "comment", "alias" }) |key| {
        if (@field(s.facets, key)) |want| {
            if (want != @field(flags, key)) @field(s.facets, key) = null;
        }
    }
    if (!flags.keyword) s.annotation = "";
}

fn refresh(w: *W) void {
    w.filter();
    if (w.current.symbol) |idx| w.highlight = std.mem.findScalar(usize, w.matches.items, idx) orelse 0;
}

pub fn notesChanged(w: *W) void {
    const s = &w.criteria.active;
    if (s.facets.comment != null or s.facets.bookmark != null or s.annotation.len != 0) refresh(w);
}

const Field = enum { min_size, max_size, start, end, group, keyword };

pub const State = struct {
    active: Saved = .{},
    group: ui.TextBuffer = .{},
    keyword: ui.TextBuffer = .{},
    fields: std.EnumArray(Field, ui.TextBuffer) = .initFill(.{}),
    draft: Saved = .{},
    dirty: bool = false,
    hits: usize = 0,
    selected: usize = 0,

    pub fn deinit(s: *State) void {
        s.group.deinit();
        s.keyword.deinit();
        for (&s.fields.values) |*b| b.deinit();
    }

    pub fn restore(s: *State, data: Saved) void {
        s.group.set(data.group_name);
        s.keyword.set(data.annotation);
        s.active = data;
        s.active.group_name = s.group.text();
        s.active.annotation = s.keyword.text();
    }

    fn edit(s: *State, data: Saved) void {
        s.draft = data;
        s.fields.getPtr(.group).set(data.group_name);
        s.fields.getPtr(.keyword).set(data.annotation);
        inline for (.{ Field.min_size, Field.max_size, Field.start, Field.end }, .{ data.size.min, data.size.max, data.address.min, data.address.max }) |field, value| {
            var buf: [20]u8 = undefined;
            const fmt = if (field == .start or field == .end) "0x{x}" else "{d}";
            s.fields.getPtr(field).set(if (value) |n| std.fmt.bufPrint(&buf, fmt, .{n}) catch unreachable else "");
        }
        s.fields.getPtr(.min_size).focus();
        s.dirty = true;
    }

    fn text(s: *State, field: Field) []const u8 {
        return std.mem.trim(u8, s.fields.getPtr(field).text(), " \t");
    }

    fn number(s: *State, field: Field) !?u64 {
        const raw = s.text(field);
        if (raw.len == 0) return null;
        const prefix = std.ascii.startsWithIgnoreCase(raw, "0x");
        const hex = prefix or field == .start or field == .end;
        const digits = if (prefix) raw[2..] else raw;
        for (digits) |ch| {
            if (!std.ascii.isHex(ch)) return error.InvalidDigit;
        }
        return try std.fmt.parseInt(u64, digits, if (hex) 16 else 10);
    }

    fn parse(s: *State) ?[]const u8 {
        const d = &s.draft;
        d.size.min = s.number(.min_size) catch return "最小字节数需填十进制数或 0x 十六进制数";
        d.size.max = s.number(.max_size) catch return "最大字节数需填十进制数或 0x 十六进制数";
        d.address.min = s.number(.start) catch return "起始地址请输入十六进制数";
        d.address.max = s.number(.end) catch return "结束地址请输入十六进制数";
        d.group_name = s.text(.group);
        d.annotation = s.text(.keyword);
        return d.problem();
    }

    fn preview(s: *State, w: *W) void {
        s.dirty = false;
        w.dialog_error = s.parse();
        if (w.dialog_error != null) return;
        const query = @import("functions.zig").Query.init(std.mem.trim(u8, w.query.text(), " \t"));
        var m = Matcher.init(w, &s.draft);
        defer m.deinit(w.engine.gpa);
        s.hits = 0;
        s.selected = 0;
        for (0..w.functions().len) |idx| {
            if (!m.includes(w, idx) or !query.matchesBase(w, idx)) continue;
            s.hits += 1;
            if (w.multi.count() != 0 and w.multi.contains(idx)) s.selected += 1;
        }
    }
};

pub fn open(w: *W) void {
    const s = &w.criteria;
    s.edit(s.active);
    s.hits = w.matches.items.len;
    s.selected = w.multi.count();
    s.dirty = false;
}

fn fieldInput(s: *State, c: *C, field: Field, label: []const u8) bool {
    ui.key(c, label);
    const box = ui.div(c).row().w(0).grow().clip();
    defer box.end();
    const event = ui.textField(c, s.fields.getPtr(field), .{ .placeholder = label, .width = .fill, .size = 13, .select_all_on_focus = true });
    if (event.changed) s.dirty = true;
    return event.submitted;
}

fn heading(c: *C, label: []const u8) void {
    const cell = ui.div(c).row().w(if (c.size.w < 450) 56 else 76);
    defer cell.end();
    v.text(c, label, 13, v.muted);
}

fn choice(s: *State, c: *C, target: *?bool, title: []const u8, yes: []const u8, no: []const u8) void {
    ui.key(c, title);
    const line = ui.div(c).row().wFull().itemsCenter().gap(6);
    defer line.end();
    heading(c, title);
    for ([_]?bool{ null, true, false }, [_][]const u8{ "不限", yes, no }) |value, label| {
        const active = target.* == value;
        ui.key(c, label);
        const option = ui.div(c).row().w(0).grow().h(30).center().rounded(6).bg(if (active) v.selected else v.elevated).hover(v.hover).control();
        defer option.end();
        v.text(c, label, 12, if (active) v.mint else v.muted);
        if (option.clicked() and !active) {
            target.* = value;
            s.dirty = true;
            c.changed = true;
        }
    }
}

pub fn view(w: *W, c: *C) void {
    const s = &w.criteria;
    var submit = false;
    {
        const form = ui.div(c).column().wFull().gap(9);
        const body = if (c.size.h < 424) form else form.grow().scrollY();
        defer body.end();
        v.text(c, "留空不限，包含两端 · 地址按十六进制输入", 12, v.muted);
        {
            const line = ui.div(c).row().wFull().itemsCenter().gap(6);
            defer line.end();
            heading(c, "大小 (B)");
            submit = fieldInput(s, c, .min_size, "最小字节数") or submit;
            v.text(c, "至", 12, v.faint);
            submit = fieldInput(s, c, .max_size, "最大字节数") or submit;
        }
        {
            const line = ui.div(c).row().wFull().itemsCenter().gap(6);
            defer line.end();
            heading(c, "入口地址");
            submit = fieldInput(s, c, .start, "起始地址") or submit;
            v.text(c, "至", 12, v.faint);
            submit = fieldInput(s, c, .end, "结束地址") or submit;
        }
        v.rule(c);
        const facets = &s.draft.facets;
        choice(s, c, &facets.bookmark, "书签", "有书签", "无书签");
        choice(s, c, &facets.comment, "注释", "有注释", "无注释");
        choice(s, c, &facets.alias, "别名", "有别名", "无别名");
        choice(s, c, &facets.grouped, "分组", "已分组", "未分组");
        {
            const line = ui.div(c).row().wFull().itemsCenter().gap(6);
            defer line.end();
            heading(c, "分组名");
            submit = fieldInput(s, c, .group, "分组名包含") or submit;
        }
        {
            const line = ui.div(c).row().wFull().itemsCenter().gap(6);
            defer line.end();
            heading(c, "标注");
            submit = fieldInput(s, c, .keyword, "注释或书签名包含") or submit;
        }
        v.text(c, "书签和注释包含函数内的指令标注", 12, v.muted);
        const name = std.mem.trim(u8, w.query.text(), " \t");
        const status = if (w.review.filter) |f| f.label() else "全部进度";
        const color = if (w.colors.filter) |id| w.colors.label(id) else "全部颜色";
        v.text(c, c.print("同时满足  {s} · {s} · {s}", .{ status, color, if (name.len != 0) name else "全部名称" }), 12, v.muted);
    }
    if (s.dirty) s.preview(w);
    if (w.dialog_error) |msg| {
        v.text(c, msg, 13, v.red);
    } else {
        const status = ui.div(c).row().wFull().itemsCenter().gap(10);
        defer status.end();
        v.text(c, c.print("匹配 {d} / {d} 个函数", .{ s.hits, w.functions().len }), 14, if (s.hits == 0) v.gold else v.mint);
        if (w.multi.count() != 0) v.text(c, c.print("保留已选 {d} / {d}", .{ s.selected, w.multi.count() }), 12, v.muted);
    }
    const footer = ui.div(c).row().wFull().h(38).itemsCenter().gap(8);
    defer footer.end();
    if (v.button(c, "", "清空条件", "", false)) {
        s.edit(.{});
        c.changed = true;
        return;
    }
    v.space(c);
    const compact = c.size.w < 450;
    if (v.button(c, "", "取消", if (compact) "" else "Esc", false)) return w.dismiss(c);
    if (w.dialog_error != null) {
        const disabled = ui.div(c).row().h(38).px(12).itemsCenter().rounded(8).bg(v.elevated);
        defer disabled.end();
        return v.text(c, "应用筛选", 13, v.faint);
    }
    if (v.button(c, "", "应用筛选", if (compact) "" else "Enter", true) or submit or c.input.key == .enter) {
        s.restore(s.draft);
        refresh(w);
        w.saved = false;
        w.show_notes = false;
        w.show_list = c.size.w < 740;
        w.dismiss(c);
    }
}
