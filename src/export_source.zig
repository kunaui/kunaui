const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const W = @import("workspace.zig").Workspace;
const Snapshot = @import("kuna.zig").Snapshot;
const project = @import("project.zig");
const v = @import("style.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const State = struct {
    all: bool = false,
    markdown: bool = false,
    comments: bool = true,
    exported: usize = 0,
    job: ?*Job = null,

    pub fn deinit(self: *State, a: Allocator) void {
        if (self.job) |job| {
            job.task.await(job.io) catch {};
            job.destroy(a);
        }
        self.* = .{};
    }
};

const Entry = struct {
    address: u64,
    code: []const u8,

    fn before(_: void, lhs: Entry, rhs: Entry) bool {
        return lhs.address < rhs.address;
    }

    // 从最终显示的声明提取原型，保留参数改名和类型修改。
    fn prototype(self: Entry) ?[]const u8 {
        const first = std.mem.sliceTo(self.code, '\n');
        const decl = first[0 .. std.mem.find(u8, first, "//") orelse first.len];
        const header = std.mem.trim(u8, std.mem.sliceTo(decl, '{'), " \t\r");
        if (!std.mem.endsWith(u8, header, ")") or std.mem.findScalar(u8, header, '(') == null) return null;
        return header;
    }
};

const Comment = struct {
    owner: u64,
    address: u64,
    text: []const u8,
    line: ?usize,

    fn before(_: void, lhs: Comment, rhs: Comment) bool {
        if (lhs.owner != rhs.owner) return lhs.owner < rhs.owner;
        if (lhs.line != rhs.line) return lhs.line == null or (rhs.line != null and lhs.line.? < rhs.line.?);
        return lhs.address < rhs.address;
    }

    fn write(self: Comment, out: *Writer) !void {
        try out.print("// 0x{x}  ", .{self.address});
        var lines = std.mem.splitAny(u8, self.text, "\r\n");
        while (lines.next()) |line| {
            try out.writeAll(line);
            if (std.mem.endsWith(u8, line, "\\")) try out.writeByte(' ');
            try out.writeByte('\n');
            if (lines.peek() != null) try out.writeAll("//   ");
        }
    }
};

fn available(page: ?*Snapshot) bool {
    const p = page orelse return false;
    return p.request.kind == .pseudocode and p.code.len != 0 and p.problem == null;
}

fn count(w: *const W) usize {
    var n: usize = 0;
    var it = w.pages.ofKind(.pseudocode);
    while (it.next()) |slot| n += @intFromBool(available(slot.*));
    return n;
}

fn render(a: Allocator, w: *const W, page: *const Snapshot) ![]const u8 {
    const code = std.mem.trim(u8, page.code, "\r\n");
    if (!w.book.hasLabels()) return a.dupe(u8, code);
    if (page.index.tokens.len != 0) {
        var text: std.ArrayList(u8) = .empty;
        try text.ensureTotalCapacityPrecise(a, code.len);
        for (page.index.tokens) |token| try text.appendSlice(a, @import("pseudocode.zig").display(w, token));
        return std.mem.trimEnd(u8, text.items, "\r\n");
    }
    // 旧库没有标记，只替换声明中确切匹配的原名。
    const address = page.request.address;
    const alias = w.book.codeLabel(address, "");
    if (alias.len != 0) {
        const prefix = std.mem.trimEnd(u8, std.mem.sliceTo(code, '('), " \t");
        for (w.functions()) |f| {
            if (f.address != address or f.name.len == 0 or prefix.len == code.len) continue;
            if (!std.mem.endsWith(u8, prefix, f.name)) continue;
            const start = prefix.len - f.name.len;
            if (start != 0 and (std.ascii.isAlphanumeric(prefix[start - 1]) or prefix[start - 1] == '_')) continue;
            return std.mem.concat(a, u8, &.{ prefix[0..start], alias, code[prefix.len..] });
        }
    }
    return a.dupe(u8, code);
}

// Markdown 代码块必须容纳伪代码字符串或注释里的反引号。
fn fenceLength(text: []const u8) usize {
    var longest: usize = 2;
    var run: usize = 0;
    for (text) |ch| {
        run = if (ch == '`') run + 1 else 0;
        longest = @max(longest, run);
    }
    return longest + 1;
}

fn fence(out: *Writer, n: usize, begin: bool) !void {
    if (n == 0) return;
    try out.splatByteAll('`', n);
    try out.writeAll(if (begin) "c\n" else "\n");
}

const Job = struct {
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    path: []const u8,
    input: []const u8,
    database: []const u8,
    types: []const u8,
    markdown: bool,
    entries: []Entry,
    comments: []Comment,
    task: std.Io.Future(anyerror!void) = undefined,
    done: std.atomic.Value(bool) = .init(false),

    fn destroy(job: *Job, a: Allocator) void {
        job.arena.deinit();
        a.destroy(job);
    }

    // 后台只读独立副本，关掉对话框后可以继续编辑或清空缓存。
    fn start(w: *W, n: usize) !*Job {
        const path = w.input.text();
        if (std.mem.trim(u8, path, " \t\r\n").len == 0 or std.mem.findAny(u8, path, "\x00\r\n") != null or std.fs.path.isSep(path[path.len - 1])) return error.InvalidPath;
        if (project.isDatabase(path)) return error.ReservedPath;
        const gpa = w.engine.gpa;
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const entries = try a.alloc(Entry, n);
        if (w.exporter.all) {
            var it = w.pages.ofKind(.pseudocode);
            var i: usize = 0;
            while (it.next()) |slot| {
                const page = slot.*;
                if (!available(page)) continue;
                entries[i] = .{ .address = page.request.address, .code = try render(a, w, page) };
                i += 1;
            }
        } else {
            entries[0] = .{ .address = w.current.address, .code = try render(a, w, w.cached(.pseudocode).?) };
        }
        var comments: std.ArrayList(Comment) = .empty;
        if (w.exporter.comments) {
            for (w.book.rows.items) |note| {
                if (note.comment.len == 0 or (!w.exporter.all and note.owner != w.current.address)) continue;
                const page = w.pages.get(.{ .kind = .pseudocode, .address = note.owner }) orelse continue;
                if (!available(page)) continue;
                try comments.append(a, .{ .address = note.address, .owner = note.owner, .text = try a.dupe(u8, note.comment), .line = page.sourceLine(note.address) });
            }
        }
        const owned_path = try a.dupe(u8, path);
        const input = try a.dupe(u8, w.inventory.?.request.path);
        const database = try a.dupe(u8, w.database_path.text());
        const types = try a.dupe(u8, w.types.text);
        job.* = .{
            .arena = arena,
            .io = w.engine.io,
            .path = owned_path,
            .input = input,
            .database = database,
            .types = types,
            .markdown = w.exporter.markdown,
            .entries = entries,
            .comments = comments.items,
        };
        job.task = try job.io.concurrent(run, .{job});
        return job;
    }

    fn run(job: *Job) anyerror!void {
        defer job.done.store(true, .release);
        const io = job.io;
        if (project.sameTarget(io, job.path, job.input) or project.sameTarget(io, job.path, job.database)) return error.ReservedPath;
        var file = try std.Io.Dir.cwd().createFileAtomic(io, job.path, .{});
        defer file.deinit(io);
        std.mem.sort(Entry, job.entries, {}, Entry.before);
        std.mem.sort(Comment, job.comments, {}, Comment.before);
        var buffer: [16384]u8 = undefined;
        var writer = file.file.writer(io, &buffer);
        try job.write(&writer.interface);
        try writer.interface.flush();
        try file.file.sync(io);
        // 原子新建，提交时才出现的同名文件也绝不覆盖。
        try file.link(io);
    }

    fn write(job: *const Job, out: *Writer) !void {
        var ticks: usize = 0;
        if (job.markdown) {
            ticks = fenceLength(job.types);
            for (job.entries) |entry| ticks = @max(ticks, fenceLength(entry.code));
            for (job.comments) |note| ticks = @max(ticks, fenceLength(note.text));
        }
        try out.print("{s}伪代码 · {d} 个函数\n\n", .{ if (job.markdown) "# " else "// ", job.entries.len });
        if (job.types.len != 0) {
            try out.writeAll(if (job.markdown) "## 本地类型\n\n" else "// 本地类型\n");
            try fence(out, ticks, true);
            try out.print("{s}\n", .{job.types});
            try fence(out, ticks, false);
            try out.writeByte('\n');
        }
        var has_prototypes = false;
        for (job.entries) |entry| {
            const decl = entry.prototype() orelse continue;
            if (!has_prototypes) {
                try out.writeAll(if (job.markdown) "## 函数原型\n\n" else "// 函数原型\n");
                try fence(out, ticks, true);
                has_prototypes = true;
            }
            try out.print("{s};  // 0x{x}\n", .{ decl, entry.address });
        }
        if (has_prototypes) try fence(out, ticks, false);
        var i: usize = 0;
        for (job.entries) |entry| {
            try out.print("\n{s}0x{x}\n", .{ if (job.markdown) "## " else "// ", entry.address });
            if (job.markdown) try out.writeByte('\n');
            try fence(out, ticks, true);
            while (i < job.comments.len and job.comments[i].owner == entry.address and job.comments[i].line == null) : (i += 1) try job.comments[i].write(out);
            // 一条指令映射多行时只在首处导出，避免重复。
            var lines = std.mem.splitScalar(u8, entry.code, '\n');
            var index: usize = 0;
            while (lines.next()) |line| : (index += 1) {
                try out.writeAll(line);
                if (i < job.comments.len and job.comments[i].owner == entry.address and job.comments[i].line == index) {
                    try out.writeAll("  ");
                    while (i < job.comments.len and job.comments[i].owner == entry.address and job.comments[i].line == index) : (i += 1) try job.comments[i].write(out);
                } else try out.writeByte('\n');
            }
            try fence(out, ticks, false);
        }
    }
};

pub fn errorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.PathAlreadyExists => "文件已存在，请换一个文件名。",
        error.ReservedPath => "不能导出到原文件或数据库，请更换路径。",
        error.InvalidPath => "请输入有效的文件路径。",
        error.FileNotFound, error.NotDir => "找不到目标目录，请检查路径。",
        error.PermissionDenied, error.AccessDenied, error.ReadOnlyFileSystem => "目标目录不可写，请更换位置。",
        error.NoSpaceLeft => "磁盘空间不足，未写入文件。",
        else => "导出失败，请检查目标位置和可用空间。",
    };
}

fn failure(w: *W, err: anyerror) void {
    const msg = errorMessage(err);
    if (w.dialog == .export_code) w.dialog_error = msg else w.error_message.set(msg);
}

pub fn sync(w: *W) void {
    const s = &w.exporter;
    const job = s.job orelse return;
    if (!job.done.load(.acquire)) return;
    defer job.destroy(w.engine.gpa);
    s.job = null;
    job.task.await(job.io) catch |err| {
        w.output.add(w, true, "导出伪代码 · {s}", .{@errorName(err)});
        return failure(w, err);
    };
    s.exported = job.entries.len;
    w.output.add(w, false, "导出 {d} 个函数 · {s}", .{ job.entries.len, job.path });
}

fn suggested(w: *const W, a: Allocator) []const u8 {
    const s = &w.exporter;
    const path = if (w.database_path.text().len != 0) w.database_path.text() else w.inventory.?.request.path;
    const base = if (std.ascii.endsWithIgnoreCase(path, ".kdb")) path[0 .. path.len - 4] else path;
    const ext: []const u8 = if (s.markdown) "md" else "c";
    if (s.all) return std.fmt.allocPrint(a, "{s}.all.{s}", .{ base, ext }) catch @panic("OOM");
    return std.fmt.allocPrint(a, "{s}.0x{x}.{s}", .{ base, w.current.address, ext }) catch @panic("OOM");
}

pub fn open(w: *W) void {
    const s = &w.exporter;
    if (s.job) |job| return w.input.set(job.path);
    s.all = !available(w.cached(.pseudocode));
    s.exported = 0;
    const name = suggested(w, w.engine.gpa);
    defer w.engine.gpa.free(name);
    w.input.set(name);
    w.input.want_selection = .{ 0, name.len };
}

fn changed(w: *W) void {
    w.dialog_error = null;
    w.exporter.exported = 0;
}

fn select(w: *W, c: *ui.Context, all: bool, markdown: bool) void {
    const s = &w.exporter;
    if (s.all == all and s.markdown == markdown) return;
    const path = w.input.text();
    const auto = std.mem.eql(u8, path, suggested(w, c.alloc()));
    const old: []const u8 = if (s.markdown) ".md" else ".c";
    const update_ext = markdown != s.markdown and std.ascii.endsWithIgnoreCase(path, old);
    s.all = all;
    s.markdown = markdown;
    if (auto) {
        w.input.set(suggested(w, c.alloc()));
    } else if (update_ext) {
        w.input.set(c.print("{s}{s}", .{ path[0 .. path.len - old.len], if (markdown) ".md" else ".c" }));
    }
    changed(w);
}

fn browse(w: *W) void {
    const path = nanoui.dialog.save(w.engine.gpa, .{
        .title = "导出伪代码",
        .name = std.fs.path.basename(w.input.text()),
        .extensions = if (w.exporter.markdown) &.{"md"} else &.{"c"},
    }) catch {
        w.dialog_error = "无法打开文件选择器，请输入路径。";
        return;
    } orelse return;
    defer w.engine.gpa.free(path);
    w.input.set(path);
    changed(w);
}

pub fn view(w: *W, c: *ui.Context) void {
    const s = &w.exporter;
    if (s.job) |job| {
        v.text(c, c.print("正在导出 {d} 个函数…", .{job.entries.len}), 15, v.mint);
        v.text(c, job.path, 13, v.muted);
        v.text(c, "关闭此窗口后仍会继续写入。", 13, v.muted);
        return;
    }
    const total = count(w);
    const current = available(w.cached(.pseudocode));
    const compact = c.size.h < 535;
    const narrow = c.size.w < 440;
    const body = ui.div(c).column().wFull().gap(if (compact) 6 else 13);
    defer body.end();
    if (!compact) v.text(c, "导出范围", 13, v.muted);
    {
        const bar = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer bar.end();
        if (v.button(c, "", "当前函数", "", !s.all)) select(w, c, false, s.markdown);
        if (v.button(c, "", "全部缓存", c.print("{d}", .{total}), s.all)) select(w, c, true, s.markdown);
    }
    const n = if (s.all) total else @as(usize, @intFromBool(current));
    if (n == 0) {
        v.text(c, c.print("尚无可用伪代码，请先用 {s} 反编译。", .{w.keys.hint(.pseudo)}), 13, v.gold);
    } else if (s.all) {
        v.text(c, c.print("按地址导出 {d} 个函数，跳过未缓存的函数。", .{total}), 13, v.muted);
    } else {
        const name = if (w.symbol()) |f| w.book.name(f) else "";
        v.text(c, c.print("1 个函数   ·   0x{x}   {s}", .{ w.current.address, name }), 13, v.muted);
    }
    if (!compact) v.text(c, "文件格式", 13, v.muted);
    {
        const bar = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer bar.end();
        if (v.button(c, "", "C 伪代码", "", !s.markdown)) select(w, c, s.all, false);
        if (v.button(c, "", "Markdown", "", s.markdown)) select(w, c, s.all, true);
    }
    {
        const bar = ui.div(c).row().wFull().itemsCenter().gap(10);
        defer bar.end();
        if (v.button(c, "", "包含注释", if (s.comments) "开" else "关", false)) {
            s.comments = !s.comments;
            changed(w);
        }
        if (!narrow) v.text(c, "保留函数别名、原型和本地类型。", 12, v.muted);
    }
    if (!compact) {
        v.rule(c);
        v.text(c, "保存位置", 13, v.muted);
    }
    const bar = ui.div(c).row().wFull().itemsCenter().gap(8);
    const input = ui.div(c).row().w(0).grow();
    const field = ui.textField(c, &w.input, .{ .width = .fill, .mono = true, .placeholder = "导出文件路径" });
    input.end();
    if (field.changed) changed(w);
    if (v.button(c, "folder", "浏览…", "", false)) browse(w);
    bar.end();
    if (w.dialog_error) |err| {
        v.text(c, err, 13, v.red);
    } else if (s.exported != 0) {
        v.text(c, c.print("已导出 {d} 个函数。", .{s.exported}), 13, v.mint);
    } else v.text(c, "仅新建文件，不会覆盖已有内容。", 12, v.muted);
    const footer = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer footer.end();
    v.space(c);
    if (v.button(c, "", "关闭", "", false)) return w.dismiss(c);
    if (n != 0 and (v.button(c, "", "导出", "Enter", true) or field.submitted)) {
        changed(w);
        s.job = Job.start(w, n) catch |err| return failure(w, err);
        c.focusId(0);
    }
}
