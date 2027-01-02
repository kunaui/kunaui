const std = @import("std");
const W = @import("workspace.zig").Workspace;
const Kind = @import("kuna.zig").Kind;
const Value = std.json.Value;
const eq = std.mem.eql;

pub const Detail = struct {
    batch_id: u64 = 0,
    view: ?Kind = null,
    count: ?usize = null,
    changed: ?bool = null,
    problem: ?anyerror = null,
    preview: [192]u8 = undefined,
    size: u8 = 0,

    pub fn text(d: *const Detail) []const u8 {
        return d.preview[0..d.size];
    }

    // 只保留单行摘要，截断时避开 UTF-8 续字节。
    pub fn describe(d: *Detail, value: []const u8) void {
        var n = @min(value.len, d.preview.len);
        if (value.len > n) {
            n -= 3;
            while (n > 0 and value[n] & 0xc0 == 0x80) n -= 1;
        }
        for (value[0..n], 0..) |ch, i| d.preview[i] = if (std.ascii.isControl(ch)) ' ' else ch;
        if (n < value.len) {
            @memcpy(d.preview[n..][0..3], "…");
            n += 3;
        }
        d.size = @intCast(n);
    }
};

pub const Entry = struct {
    address: ?u64,
    failed: bool,
    detail: Detail = .{},
    buf: [48]u8 = undefined,
    len: u8 = 0,

    pub fn title(e: *const Entry) []const u8 {
        const name_ = e.name();
        if (std.meta.stringToEnum(@import("mcp_analysis.zig").Tool, name_)) |tool| return tool.label();
        if (eq(u8, name_, "get_shared_selection")) return "读取共享选区";
        if (eq(u8, name_, "resources/read")) return "读取工作区资源";
        if (std.meta.stringToEnum(@import("agent_databases.zig").Tool, name_)) |tool| return tool.label();
        if (std.meta.stringToEnum(@import("mcp_source.zig").Tool, name_)) |tool| return switch (tool) {
            .rename_variable => "重命名变量",
            .set_variable_type => "修改变量类型",
            .set_global_type => "修改全局类型",
            .set_prototype => "修改函数签名",
            .undo_source_edit => "撤销源码修改",
            .rename_field => "重命名字段",
            .create_struct => "创建结构体",
            .update_struct => "修改结构体",
            .batch_edit => "批量编辑",
            .undo_edit => "撤销 AI 编辑",
        };
        const tool = std.meta.stringToEnum(@import("mcp_tools.zig").Tool, name_) orelse return name_;
        return switch (tool) {
            .get_disassembly => "读取反汇编",
            .get_pseudocode => "读取伪代码",
            .get_xrefs => "查询交叉引用",
            .list_functions => "查找函数",
            .list_strings => "查找字符串",
            .list_annotations => "查找标注",
            .list_variables => "读取变量",
            .list_local_types => "读取本地类型",
            .list_fields => "读取字段",
            .list_globals => "查找全局变量",
            .list_global_usages => "查询全局变量使用位置",
            .suggest_prototype => "推断函数签名",
            .navigate => "跳转",
            .rename => "重命名",
            .set_comment => "修改注释",
            .kunaui_status => "查看工作区",
        };
    }

    pub fn reason(e: *const Entry) []const u8 {
        const err = e.detail.problem orelse return "调用失败";
        return switch (err) {
            error.NotCached => "尚未缓存",
            error.Busy => "工作区忙碌",
            error.ReadOnly => "未授予编辑权限",
            error.NavigationPaused => "已暂停 AI 跳转",
            error.EditConflict => "本地内容已修改",
            error.InvalidArguments => "参数无效",
            error.UnknownAddress => "地址未知",
            error.EditCancelled => "已取消",
            error.UserRejected => "已拒绝，未应用",
            error.EmptyPreview => "没有可核对的修改",
            error.Rejected => "验证失败，未应用",
            error.SourceUnavailable => "原文件不可用",
            else => @errorName(err),
        };
    }

    pub fn name(self: *const Entry) []const u8 {
        return if (self.len == 0) "未知工具" else self.buf[0..self.len];
    }
};

// 仅保留本次服务的调用摘要，不引用请求缓冲区。
pub const Log = struct {
    pub const capacity = 64;
    entries: [capacity]Entry = undefined,
    len: usize = 0,
    total: u64 = 0,
    marker: ?u64 = null,
    expanded: bool = false,
    reveal: bool = false,

    pub fn record(self: *Log, name: []const u8, address: ?u64, detail: Detail) void {
        self.add(name, address, detail.problem != null);
        self.entries[(self.total - 1) % capacity].detail = detail;
        self.reveal = true;
        if (detail.problem == null and address != null) self.marker = self.total;
        if (detail.changed == true and address == null) self.marker = null;
        if (self.marker) |seq| if (self.total - seq >= self.len) {
            self.marker = null;
        };
    }

    pub fn marked(self: *const Log) ?*const Entry {
        const seq = self.marker orelse return null;
        const offset = self.total - seq;
        return if (offset < self.len) self.at(@intCast(offset)) else null;
    }

    pub fn edited(self: *Log, w: *const W, name: []const u8, address: ?u64, args: Value, changed: bool) void {
        var d = Detail{ .changed = changed };
        var addr = address;
        if (changed and !eq(u8, name, "undo_edit")) {
            const batch = w.mcp.history.batch(0);
            d.batch_id = batch.id;
            if (eq(u8, name, "batch_edit")) d.count = batch.rows.len;
            const step = w.mcp.history.at(0);
            var buf: [384]u8 = undefined;
            if (step.annotations.len != 0) {
                const note = step.annotations[0];
                addr = note.after.address;
                d.view = if (note.after.data) .object else .assembly;
                if (!eq(u8, note.before.alias, note.after.alias)) {
                    const original = @import("globals.zig").original(w, addr.?) orelse if (w.map.function(w, addr.?)) |f| f.name else "原名";
                    const from = if (note.before.alias.len == 0) original else note.before.alias;
                    const to = if (note.after.alias.len == 0) original else note.after.alias;
                    d.describe(std.fmt.bufPrint(&buf, "{s} → {s}", .{ from, to }) catch to);
                } else d.describe(if (note.after.comment.len == 0) "已删除注释" else note.after.comment);
            } else if (step.functions.len != 0) {
                const code = step.functions[0];
                d.view = .pseudocode;
                addr = code.address;
                if (code.edits.after.len > code.edits.before.len) {
                    const e = code.edits.after[code.edits.before.len];
                    d.describe(if (e.kind == .prototype) e.value else std.fmt.bufPrint(&buf, "{s} → {s}", .{ e.target, e.value }) catch e.value);
                }
            } else if (step.globals.len != 0) {
                const change = step.globals[0];
                addr = change.address;
                d.view = .object;
                d.describe(if (change.after.len == 0) "恢复类型推断" else change.after);
            } else if (args.object.get("name")) |n| d.describe(n.string);
        }
        self.record(name, addr, d);
    }

    pub fn add(self: *Log, name: []const u8, address: ?u64, failed: bool) void {
        const entry = &self.entries[self.total % capacity];
        self.total += 1;
        self.len = @min(self.len + 1, capacity);
        entry.* = .{ .address = address, .failed = failed };
        // 客户端可能传入任意文本，非工具标识符不回显。
        if (name.len > entry.buf.len) return;
        for (name) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-' and ch != '.') return;
        }
        @memcpy(entry.buf[0..name.len], name);
        entry.len = @intCast(name.len);
    }

    // 从最新一条开始，序号为 total - index。
    pub fn at(self: *const Log, index: usize) *const Entry {
        std.debug.assert(index < self.len);
        return &self.entries[(self.total - 1 - index) % capacity];
    }
};
