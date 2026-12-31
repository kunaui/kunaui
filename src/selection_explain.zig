const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const W = @import("workspace.zig").Workspace;
const C = ui.Context;
const Page = @import("kuna.zig").Snapshot;
const kuna = @import("kuna.zig");
const selection = @import("listing_selection.zig");
const capture = @import("mcp_selection.zig");
const v = @import("style.zig");
const A = std.mem.Allocator;

pub const Mapping = struct {
    line: usize,
    address: u64,
};

const max_preview = 4096;
const max_mappings = 1024;

pub const State = struct {
    visible: bool = false,
    text: ?[]const u8 = null,
    address: u64 = 0,
    kind: kuna.Kind = .assembly,
    lines: usize = 0,
    mappings: []Mapping = &.{},
    status: []const u8 = "",
    error_text: []const u8 = "",

    pub fn deinit(s: *State, a: A) void {
        s.detach(a);
    }

    pub fn available(s: *const State) bool {
        return s.text != null;
    }

    pub fn capturedText(s: *const State) []const u8 {
        return s.text orelse "";
    }

    pub fn close(s: *State, a: A) void {
        s.visible = false;
        s.detach(a);
    }

    pub fn detach(s: *State, a: A) void {
        if (s.text) |text| a.free(text);
        if (s.mappings.len != 0) a.free(s.mappings);
        s.text = null;
        s.mappings = &.{};
        s.address = 0;
        s.kind = .assembly;
        s.lines = 0;
        s.status = "";
        s.error_text = "";
    }

    // 只在当前页面存在有效选区时捕获，普通光标和导航不受影响。
    pub fn open(s: *State, w: *W, c: *C) bool {
        const page = capture.selectedPage(w) orelse {
            s.status = "";
            s.error_text = "请先选择代码。";
            return false;
        };
        const captured = capture.capture(w, c, page, .chat, false) catch |err| {
            s.status = "";
            s.error_text = switch (err) {
                error.NoSelection => "请先选择代码。",
                error.OutOfMemory => "内存不足，无法捕获选区。",
                else => "内容过大，请缩小选区。",
            };
            return false;
        };
        const mapped = buildMappings(w, page) catch |err| {
            w.engine.gpa.free(captured.bytes);
            s.status = "";
            s.error_text = if (err == error.OutOfMemory) "内存不足，无法保存地址映射。" else "无法保存地址映射。";
            return false;
        };
        s.detach(w.engine.gpa);
        s.text = captured.bytes;
        s.address = page.request.address;
        s.kind = page.request.kind;
        s.lines = captured.lines;
        s.mappings = mapped;
        s.visible = true;
        s.status = "已捕获选区。";
        s.error_text = "";
        c.changed = true;
        return true;
    }

    // 转移所有权给聊天附件，避免对同一份捕获内容再次编码或复制。
    pub fn sendToAI(s: *State, w: *W, c: *C) bool {
        const text = s.text orelse {
            s.status = "";
            s.error_text = "没有可发送的选区。";
            return false;
        };
        if (!w.chat.visible) w.chat.toggle(c);
        w.chat.detach(w.engine.gpa);
        w.chat.targets = .{};
        w.chat.queue.visible = false;
        w.chat.target_editor.visible = false;
        w.chat.write_owner = null;
        w.chat.problem = null;
        w.chat.context = .{
            .text = text,
            .address = s.address,
            .source = s.kind == .pseudocode,
            .lines = s.lines,
            .whole = false,
        };
        s.text = null;
        if (s.mappings.len != 0) w.engine.gpa.free(s.mappings);
        s.mappings = &.{};
        s.visible = false;
        s.status = "已附加到 AI 对话。";
        s.error_text = "";
        c.changed = true;
        return true;
    }

    pub fn copy(s: *const State, c: *C) bool {
        const text = s.text orelse return false;
        c.clipboard.write(c.clipboard.ctx, text);
        return true;
    }

    pub fn view(s: *State, w: *W, c: *C) void {
        if (!s.visible and !s.available()) return;
        const body = ui.div(c).column().wFull().gap(10).px(12).py(10);
        defer body.end();
        v.text(c, "选区说明", 16, v.ink);
        if (s.text) |text| {
            v.text(c, c.print("{s} · 0x{x} · {d} 行", .{ @tagName(s.kind), s.address, s.lines }), 12, v.muted);
            if (s.mappings.len != 0) {
                v.text(c, "地址映射", 12, v.muted);
                const n = @min(s.mappings.len, 8);
                for (s.mappings[0..n]) |item| v.mono(c, c.print("第 {d} 行  0x{x}", .{ item.line, item.address }), 12, v.faint);
                if (s.mappings.len > n) v.text(c, c.print("还有 {d} 个地址…", .{s.mappings.len - n}), 12, v.faint);
            }
            v.text(c, "预览", 12, v.muted);
            const preview = text[0..@min(text.len, max_preview)];
            const box = ui.div(c).wFull().maxH(220).p(8).rounded(6).bg(v.panel);
            defer box.end();
            ui.text(c, preview, .{ .size = 12, .color = v.ink, .mono = true, .wrap = true });
            if (text.len > preview.len) v.text(c, "预览已截断。", 11, v.muted);
            const buttons = ui.div(c).row().wFull().gap(8);
            defer buttons.end();
            if (v.button(c, "copy", "复制", "", false)) _ = s.copy(c);
            if (v.button(c, "sparkles", "发送到 AI", "", true)) _ = s.sendToAI(w, c);
            if (v.button(c, "arrow.down.doc", "保存为 Markdown", "", false)) s.saveMarkdown(w, c);
        }
        if (s.status.len != 0) v.text(c, s.status, 12, v.mint);
        if (s.error_text.len != 0) v.text(c, s.error_text, 12, v.red);
    }

    fn saveMarkdown(s: *State, w: *W, c: *C) void {
        const text = s.text orelse return;
        const path = nanoui.dialog.save(w.engine.gpa, .{
            .title = "保存选区 Markdown",
            .name = c.print("selection-0x{x}.md", .{s.address}),
            .extensions = &.{"md"},
        }) catch {
            s.error_text = "无法打开文件选择器。";
            return;
        } orelse return;
        defer w.engine.gpa.free(path);
        if (path.len == 0 or std.mem.findAny(u8, path, "\x00\r\n") != null or std.fs.path.isSep(path[path.len - 1])) {
            s.error_text = "文件路径无效。";
            return;
        }
        if (@import("project.zig").isDatabase(path)) {
            s.error_text = "不能覆盖数据库文件。";
            return;
        }
        var file = std.Io.Dir.cwd().createFileAtomic(w.engine.io, path, .{}) catch {
            s.error_text = "无法创建文件，目标可能已存在。";
            return;
        };
        defer file.deinit(w.engine.io);
        var buffer: [4096]u8 = undefined;
        var writer = file.file.writer(w.engine.io, &buffer);
        writer.interface.print("# 选区 · 0x{x}\n\n```{s}\n{s}\n```\n", .{ s.address, @tagName(s.kind), text }) catch {
            s.error_text = "写入 Markdown 失败。";
            return;
        };
        writer.interface.flush() catch {
            s.error_text = "写入 Markdown 失败。";
            return;
        };
        file.file.sync(w.engine.io) catch {
            s.error_text = "写入 Markdown 失败。";
            return;
        };
        file.link(w.engine.io) catch {
            s.error_text = "无法完成文件保存。";
            return;
        };
        s.status = "Markdown 已保存。";
        s.error_text = "";
    }
};

fn buildMappings(w: *W, page: *const Page) ![]Mapping {
    const range = selection.range(w, page) orelse return error.NoSelection;
    var result: std.ArrayList(Mapping) = .empty;
    defer result.deinit(w.engine.gpa);
    var i = range.first;
    var line: usize = 1;
    const pairs = @import("adrl.zig").index(w, page);
    while (i < range.end) {
        if (result.items.len >= max_mappings) return error.TooLarge;
        if (page.request.kind == .pseudocode) {
            for (page.sourceAddresses(i)) |address| {
                if (result.items.len >= max_mappings) return error.TooLarge;
                try result.append(w.engine.gpa, .{ .line = line, .address = address });
            }
            i += 1 + page.folds.hidden(i);
        } else {
            const n: usize = if (pairs.pair(i) != null) 2 else 1;
            for (page.instructions[i..][0..n]) |instruction| {
                if (result.items.len >= max_mappings) return error.TooLarge;
                try result.append(w.engine.gpa, .{ .line = line, .address = instruction.address });
            }
            i += n;
        }
        line += 1;
    }
    return result.toOwnedSlice(w.engine.gpa);
}
