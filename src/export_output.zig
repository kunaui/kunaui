const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const project = @import("project.zig");
const Allocator = std.mem.Allocator;

// 预览与后台写入共用一份快照。
pub const State = struct {
    bytes: []const u8 = "",
    count: usize = 0,
    job: ?*Job = null,
    saved: bool = false,

    pub fn deinit(self: *State, a: Allocator) void {
        if (self.job) |job| {
            job.task.await(job.io) catch {};
            job.destroy(a);
        }
        a.free(self.bytes);
        self.* = .{};
    }

    pub fn close(self: *State, a: Allocator) void {
        if (self.job == null) self.deinit(a);
    }

    pub fn open(self: *State, w: *W) void {
        if (self.job) |job| return w.input.set(job.path);
        self.deinit(w.engine.gpa);
        self.bytes = w.output.exportText(w.engine.gpa) catch @panic("OOM");
        self.count = std.mem.countScalar(u8, self.bytes, '\n');
        const db = w.database_path.text();
        w.input.set(if (db.len > 0) db else w.inventory.?.request.path);
        _ = w.input.insert(w.input.text().len, ".log");
        w.input.want_selection = .{ 0, w.input.text().len };
    }

    pub fn sync(self: *State, w: *W) void {
        const job = self.job orelse return;
        if (!job.done.load(.acquire)) return;
        defer job.destroy(w.engine.gpa);
        self.job = null;
        defer if (w.dialog != .export_output) self.close(w.engine.gpa);
        job.task.await(job.io) catch |err| return failure(w, err);
        self.saved = true;
    }
};

const Job = struct {
    io: std.Io,
    path: []const u8,
    bytes: []const u8,
    task: std.Io.Future(anyerror!void) = undefined,
    done: std.atomic.Value(bool) = .init(false),

    fn start(w: *W, bytes: []const u8) !*Job {
        const path = w.input.text();
        if (std.mem.trim(u8, path, " \t\r\n").len == 0 or std.mem.findAny(u8, path, "\x00\r\n") != null or std.fs.path.isSep(path[path.len - 1])) return error.InvalidPath;
        if (project.isDatabase(path) or project.sameTarget(w.engine.io, path, w.inventory.?.request.path) or project.sameTarget(w.engine.io, path, w.database_path.text())) return error.ReservedPath;
        const a = w.engine.gpa;
        const job = try a.create(Job);
        errdefer a.destroy(job);
        job.* = .{ .io = w.engine.io, .bytes = bytes, .path = try a.dupe(u8, path) };
        errdefer a.free(job.path);
        job.task = try job.io.concurrent(write, .{job});
        return job;
    }

    fn destroy(job: *Job, a: Allocator) void {
        a.free(job.path);
        a.destroy(job);
    }

    fn write(job: *Job) anyerror!void {
        defer job.done.store(true, .release);
        const io = job.io;
        var file = try std.Io.Dir.cwd().createFileAtomic(io, job.path, .{
            .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
        });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, job.bytes);
        try file.file.sync(io);
        try file.link(io);
    }
};

fn failure(w: *W, err: anyerror) void {
    const message = @import("export_source.zig").errorMessage(err);
    if (w.dialog == .export_output) w.dialog_error = message else w.error_message.set(message);
}

fn browse(w: *W) void {
    const path = nanoui.dialog.save(w.engine.gpa, .{ .title = "导出可见日志", .name = std.fs.path.basename(w.input.text()), .extensions = &.{"log"} }) catch {
        w.dialog_error = "无法打开文件选择器，请输入路径。";
        return;
    } orelse return;
    defer w.engine.gpa.free(path);
    w.input.set(path);
    w.dialog_error = null;
}

pub fn view(w: *W, c: *ui.Context) void {
    const s = &w.output.exporter;
    const compact = c.size.w < 540;
    {
        const bar = ui.div(c).row().wFull().itemsCenter().gap(10);
        defer bar.end();
        v.text(c, c.print("{d} 条记录", .{s.count}), 14, v.mint);
        v.mono(c, c.print("{d} B", .{s.bytes.len}), 12, v.muted);
        v.space(c);
        v.mono(c, "UTF-8 · TSV", 12, v.muted);
    }
    {
        const box = ui.div(c).column().wFull().bg(v.bg).rounded(8).border(v.border).p(11).gap(8).clip();
        defer box.end();
        var lines = std.mem.tokenizeScalar(u8, s.bytes, '\n');
        for (0..@min(s.count, 4)) |_| {
            var fields = std.mem.splitScalar(u8, lines.next().?, '\t');
            const number = fields.next().?;
            const status = fields.next().?;
            const row = ui.div(c).row().wFull().itemsCenter().gap(9);
            defer row.end();
            v.mono(c, number, 12, v.faint);
            v.text(c, status, 12, if (std.mem.eql(u8, status, "错误")) v.red else v.mint);
            const text = fields.rest();
            const message = ui.div(c).row().w(0).grow().clip().tooltip(text, .{});
            ui.text(c, text, .{ .size = 13, .color = v.ink, .truncate = .ellipsis });
            message.end();
        }
        if (s.count > 4) v.text(c, c.print("另有 {d} 条记录", .{s.count - 4}), 12, v.muted);
    }
    if (s.job != null or s.saved) {
        v.text(c, if (s.saved) "导出完成" else "正在写入日志…", 14, v.mint);
        ui.text(c, w.input.text(), .{ .size = 13, .mono = true, .color = v.muted, .wrap = true });
        if (s.saved and v.button(c, "", "完成", "Esc", true)) w.dismiss(c);
        return;
    }
    const line = ui.div(c).row().wFull().gap(8).itemsCenter();
    const input = ui.div(c).row().w(0).grow();
    const field = ui.textField(c, &w.input, .{ .width = .fill, .size = 13, .mono = true, .placeholder = "日志文件路径 (.log)" });
    input.end();
    const choose = v.tool(c, "folder", "选择保存位置", true);
    line.end();
    if (choose) return browse(w);
    if (field.changed) w.dialog_error = null;
    ui.text(c, w.dialog_error orelse "按打开预览时的筛选结果导出，已有文件会保留。", .{ .size = 12, .color = if (w.dialog_error != null) v.red else v.muted, .wrap = true });
    const buttons = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer buttons.end();
    v.space(c);
    if (v.button(c, "", "取消", if (compact) "" else "Esc", false)) return w.dismiss(c);
    if (v.button(c, "square.and.arrow.up", "导出", "Enter", true) or field.submitted) {
        w.dialog_error = null;
        s.job = Job.start(w, s.bytes) catch |err| return failure(w, err);
        c.focusId(0);
    }
}
